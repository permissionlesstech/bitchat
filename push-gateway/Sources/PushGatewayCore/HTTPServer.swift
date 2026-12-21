//
// HTTPServer.swift
// PushGatewayCore
//
// Zero-dependency dual-stack (IPv6 + IPv4) POSIX TCP HTTP/1.1 server for the
// BitChat Push Gateway:
// - GET  /health              (status & counts; never exposes pubkeys or tokens)
// - POST /v1/register         (NIP-98 authenticated device token registration)
// - POST /v1/unregister       (NIP-98 authenticated removal)
// - POST /v1/test-push        (NIP-98 authenticated immediate test push via APNs)
// - POST /internal/register   (cluster-authenticated 6PN peer replication)
// - POST /internal/unregister (cluster-authenticated 6PN peer tombstone replication)
// - POST /internal/sync       (cluster-authenticated bidirectional snapshot sync)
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

/// Synchronizes signal-driven and normal-return shutdown paths so `store.flush()`
/// always executes exactly once and completes before the process exits.
public final class GracefulShutdownCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private let completed = DispatchSemaphore(value: 0)
    private let action: @Sendable () -> Void

    public init(action: @escaping @Sendable () -> Void) {
        self.action = action
    }

    /// Runs the shutdown action once (if first caller) or blocks until the in-progress
    /// shutdown action finishes.
    public func runOnceAndWait() {
        let shouldRun: Bool = lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
        if shouldRun {
            action()
            completed.signal()
        } else {
            completed.wait()
            completed.signal()
        }
    }
}

public struct HTTPRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let query: String?
    public let headers: [String: String]
    public let body: Data
    public let remoteAddress: String?

    public init(
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        remoteAddress: String? = nil,
        query: String? = nil
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.remoteAddress = remoteAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    public func queryParam(_ name: String) -> String? {
        guard let query, !query.isEmpty else { return nil }
        var comps = URLComponents()
        comps.percentEncodedQuery = query
        return comps.queryItems?.first(where: { $0.name == name })?.value
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }

    public init(statusCode: Int, json: [String: Any]) {
        self.statusCode = statusCode
        self.body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
    }

    public var statusText: String {
        switch statusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Error"
        }
    }
}

public final class PushGatewayRouter: @unchecked Sendable {
    public enum RouteScope: Equatable, Sendable {
        case all
        case publicOnly
        case internalOnly
    }

    private struct TokenBucket {
        var tokens: Double
        var lastRefill: Date
    }

    internal struct ParsedHeaderBlock: Sendable {
        let method: String
        let path: String
        let query: String?
        let headers: [String: String]
        let contentLength: Int?
    }

    private struct RateBucket {
        var timestamps: [Date]
        var limitPerMinute: Int
        var lastSeen: Date

        var isSaturated: Bool {
            timestamps.count >= limitPerMinute
        }
    }

    private let store: RegistrationStore
    private let apns: APNSClient
    private let allowedOrigins: Set<String>
    private let allowedBundleIDs: Set<String>
    private let clusterAuthToken: String?
    private let region: String?
    private let routeScope: RouteScope
    public let trustFlyClientIP: Bool
    private let onSubscriptionsChanged: @Sendable () -> Void
    private let relayCountProvider: @Sendable () -> Int
    private let connectedRelayCountProvider: (@Sendable () -> Int)?
    private let clusterPeerCountProvider: @Sendable () -> Int
    private let ownedPubkeyCountProvider: (@Sendable () -> Int)?
    private let pubkeyCountsProvider: (@Sendable () -> (registered: Int, owned: Int))?
    private let onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)?
    private let onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)?

    private let guardLock = NSLock()
    private var seenNIP98EventIDs: [String: Date] = [:]
    private var lastNIP98PruneAt: Date?
    private var rateBuckets: [String: RateBucket] = [:]
    private var preAuthIPBuckets: [String: TokenBucket] = [:]
    private var preAuthGlobalBucket: TokenBucket?
    private var newPubkeyIPBuckets: [String: TokenBucket] = [:]
    private var newPubkeyGlobalBucket: TokenBucket?
    private var healthIPBuckets: [String: TokenBucket] = [:]
    private var healthGlobalBucket: TokenBucket?
    private var cachedHealthCounts: (storeGen: UInt64, cachedAt: Date, registered: Int, owned: Int)?
    private let maxRequestsPerMinutePerPubkey: Int
    private let maxTestPushesPerMinutePerPubkey: Int
    private let preAuthPerIPCapacity: Double
    private let preAuthGlobalCapacity: Double
    private let newPubkeyPerIPPerHourCapacity: Double
    private let newPubkeyGlobalPerHourCapacity: Double
    private let minRegisterPoWBits: Int
    private let healthPerIPCapacity: Double
    private let healthGlobalCapacity: Double
    private let maxRateBuckets: Int
    private static let healthCacheTTLSeconds: TimeInterval = 2.0
    private static let maxLegacySyncResponseBytes = 3_500_000
    private static let nip98ReplayTTLSeconds: TimeInterval = TimeInterval(NIP98Verifier.maxClockSkewSeconds * 2 + 60)
    private static let nip98PruneMinIntervalSeconds: TimeInterval = 30.0
    private static let maxSeenNIP98Events = 16_384
    public static let defaultMaxRateBuckets = 8_192
    /// The app registers through Tor by default, so one address can be an exit
    /// that many unrelated users share. The global limit bounds bulk sign-ups.
    public static let defaultNewPubkeyPerIPRatePerHour = 120
    public static let defaultNewPubkeyGlobalRatePerHour = 600
    private static let maxPreAuthIPBuckets = 16_384

    public static func defaultTrustFlyClientIP(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let raw = environment["TRUST_FLY_CLIENT_IP"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            return raw == "1" || raw == "true" || raw == "yes"
        }
        if let flyApp = environment["FLY_APP_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !flyApp.isEmpty {
            return true
        }
        return false
    }

    public init(
        store: RegistrationStore,
        apns: APNSClient,
        allowedOrigins: Set<String> = [],
        allowedBundleIDs: Set<String>? = nil,
        relayCountProvider: @escaping @Sendable () -> Int = { 0 },
        connectedRelayCountProvider: (@Sendable () -> Int)? = nil,
        onSubscriptionsChanged: @escaping @Sendable () -> Void = {},
        clusterAuthToken: String? = nil,
        clusterPeerCountProvider: @escaping @Sendable () -> Int = { 1 },
        ownedPubkeyCountProvider: (@Sendable () -> Int)? = nil,
        pubkeyCountsProvider: (@Sendable () -> (registered: Int, owned: Int))? = nil,
        region: String? = nil,
        routeScope: RouteScope = .all,
        trustFlyClientIP: Bool = PushGatewayRouter.defaultTrustFlyClientIP(),
        maxRequestsPerMinutePerPubkey: Int = 30,
        maxTestPushesPerMinutePerPubkey: Int = 5,
        preAuthPerIPRatePerMinute: Int = 60,
        preAuthGlobalRatePerMinute: Int = 1_200,
        newPubkeyPerIPRatePerHour: Int = PushGatewayRouter.defaultNewPubkeyPerIPRatePerHour,
        newPubkeyGlobalRatePerHour: Int = PushGatewayRouter.defaultNewPubkeyGlobalRatePerHour,
        minRegisterPoWBits: Int = 0,
        healthPerIPRatePerMinute: Int? = nil,
        healthGlobalRatePerMinute: Int? = nil,
        maxRateBuckets: Int = PushGatewayRouter.defaultMaxRateBuckets,
        onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)? = nil,
        onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)? = nil
    ) {
        self.store = store
        self.apns = apns
        self.allowedOrigins = Set(allowedOrigins.compactMap { NIP98Verifier.normalizedOrigin(from: $0) })
        if let allowedBundleIDs, !allowedBundleIDs.isEmpty {
            self.allowedBundleIDs = allowedBundleIDs
        } else {
            self.allowedBundleIDs = [apns.defaultBundleID]
        }
        self.clusterAuthToken = clusterAuthToken
        self.region = region
        self.routeScope = routeScope
        self.trustFlyClientIP = trustFlyClientIP
        self.relayCountProvider = relayCountProvider
        self.connectedRelayCountProvider = connectedRelayCountProvider
        self.onSubscriptionsChanged = onSubscriptionsChanged
        self.clusterPeerCountProvider = clusterPeerCountProvider
        self.ownedPubkeyCountProvider = ownedPubkeyCountProvider
        self.pubkeyCountsProvider = pubkeyCountsProvider
        self.maxRequestsPerMinutePerPubkey = max(1, maxRequestsPerMinutePerPubkey)
        self.maxTestPushesPerMinutePerPubkey = max(1, maxTestPushesPerMinutePerPubkey)
        self.preAuthPerIPCapacity = Double(max(1, preAuthPerIPRatePerMinute))
        self.preAuthGlobalCapacity = Double(max(1, preAuthGlobalRatePerMinute))
        self.newPubkeyPerIPPerHourCapacity = Double(max(1, newPubkeyPerIPRatePerHour))
        self.newPubkeyGlobalPerHourCapacity = Double(max(1, newPubkeyGlobalRatePerHour))
        self.minRegisterPoWBits = max(0, min(32, minRegisterPoWBits))
        self.healthPerIPCapacity = Double(max(1, healthPerIPRatePerMinute ?? preAuthPerIPRatePerMinute))
        self.healthGlobalCapacity = Double(max(1, healthGlobalRatePerMinute ?? preAuthGlobalRatePerMinute))
        self.maxRateBuckets = max(1, maxRateBuckets)
        self.onRegisterReplicated = onRegisterReplicated
        self.onUnregisterReplicated = onUnregisterReplicated
    }

    internal func isAuthorizedInternalSyncHeader(path: String, headers: [String: String]) -> Bool {
        guard routeScope != .publicOnly,
              path == "/internal/sync",
              let expectedToken = clusterAuthToken, !expectedToken.isEmpty,
              headers["fly-client-ip"] == nil,
              let provided = headers[ClusterAuth.headerName] else {
            return false
        }
        return ClusterAuth.constantTimeEqual(provided, expectedToken)
    }

    private static func normalizeClientIP(_ raw: String?) -> String {
        guard let raw else { return "unknown" }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "unknown" }
        if trimmed.hasPrefix("::ffff:") {
            trimmed = String(trimmed.dropFirst("::ffff:".count))
        }
        return trimmed
    }

    public func resolvedClientIP(for request: HTTPRequest) -> String {
        resolvedClientIP(headers: request.headers, remoteAddress: request.remoteAddress)
    }

    internal func resolvedClientIP(headers: [String: String], remoteAddress: String?) -> String {
        if trustFlyClientIP,
           let flyIP = headers["fly-client-ip"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !flyIP.isEmpty {
            return Self.normalizeClientIP(flyIP)
        }
        return Self.normalizeClientIP(remoteAddress)
    }

    private func consumeTokenBucket(
        clientIP: String,
        perIPCapacity: Double,
        globalCapacity: Double,
        windowSeconds: Double = 60.0,
        ipBuckets: inout [String: TokenBucket],
        globalBucketStorage: inout TokenBucket?,
        now: Date
    ) -> Bool {
        let perIPRefillPerSec = perIPCapacity / windowSeconds
        let globalRefillPerSec = globalCapacity / windowSeconds

        var ipBucket = ipBuckets[clientIP] ?? TokenBucket(tokens: perIPCapacity, lastRefill: now)
        let ipElapsed = max(0, now.timeIntervalSince(ipBucket.lastRefill))
        ipBucket.tokens = min(perIPCapacity, ipBucket.tokens + ipElapsed * perIPRefillPerSec)
        ipBucket.lastRefill = now

        // Check per-IP bucket BEFORE global so one abusive IP cannot drain the global bucket.
        guard ipBucket.tokens >= 1.0 else {
            ipBuckets[clientIP] = ipBucket
            return false
        }

        var globalBucket = globalBucketStorage ?? TokenBucket(tokens: globalCapacity, lastRefill: now)
        let globalElapsed = max(0, now.timeIntervalSince(globalBucket.lastRefill))
        globalBucket.tokens = min(globalCapacity, globalBucket.tokens + globalElapsed * globalRefillPerSec)
        globalBucket.lastRefill = now

        guard globalBucket.tokens >= 1.0 else {
            globalBucketStorage = globalBucket
            return false
        }

        ipBucket.tokens -= 1.0
        globalBucket.tokens -= 1.0
        globalBucketStorage = globalBucket

        if ipBuckets[clientIP] == nil && ipBuckets.count >= Self.maxPreAuthIPBuckets {
            let staleCutoff = now.addingTimeInterval(-120)
            var staleKeys: [String] = []
            for (k, v) in ipBuckets where v.lastRefill <= staleCutoff {
                staleKeys.append(k)
            }
            for k in staleKeys {
                ipBuckets.removeValue(forKey: k)
            }
            if ipBuckets.count >= Self.maxPreAuthIPBuckets {
                let evictCount = max(1, ipBuckets.count / 4)
                let oldest = ipBuckets
                    .sorted { $0.value.lastRefill < $1.value.lastRefill }
                    .prefix(evictCount)
                for (key, _) in oldest {
                    ipBuckets.removeValue(forKey: key)
                }
            }
        }
        ipBuckets[clientIP] = ipBucket
        return true
    }

    /// Enforces pre-auth per-IP and global token-bucket rate limits BEFORE any NIP-98
    /// Base64/JSON/SHA-256/Schnorr verification so attackers cannot burn CPU or Sybil-fill `maxPubkeys`.
    private func allowPreAuthRequest(_ request: HTTPRequest, now: Date) -> Bool {
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: preAuthPerIPCapacity,
                globalCapacity: preAuthGlobalCapacity,
                ipBuckets: &preAuthIPBuckets,
                globalBucketStorage: &preAuthGlobalBucket,
                now: now
            )
        }
    }

    /// Enforces stricter per-IP and global hourly admission quotas exclusively
    /// on brand-new pubkey registrations so Sybil attacks cannot exhaust
    /// `maxPubkeys` in minutes while existing users refresh uninterrupted.
    private func allowNewPubkeyRegistration(_ request: HTTPRequest, now: Date) -> Bool {
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: newPubkeyPerIPPerHourCapacity,
                globalCapacity: newPubkeyGlobalPerHourCapacity,
                windowSeconds: 3600.0,
                ipBuckets: &newPubkeyIPBuckets,
                globalBucketStorage: &newPubkeyGlobalBucket,
                now: now
            )
        }
    }

    /// Counts leading zero bits in a lowercase 64-hex NIP-01 event ID (NIP-13 PoW).
    public static func leadingZeroBits(hex: String) -> Int {
        var bits = 0
        for byte in hex.utf8 {
            let nibble: UInt8
            switch byte {
            case 0x30...0x39: nibble = byte - 0x30
            case 0x61...0x66: nibble = byte - 0x61 + 10
            case 0x41...0x46: nibble = byte - 0x41 + 10
            default: return bits
            }
            if nibble == 0 {
                bits += 4
            } else {
                bits += Int(nibble.leadingZeroBitCount - 4)
                return bits
            }
        }
        return bits
    }

    /// Enforces dedicated pre-auth per-IP and global rate limits on `GET /health` without
    /// draining the `/v1/*` token buckets. Exempts internal non-proxied Fly.io health probes
    /// (`trustFlyClientIP && Fly-Client-IP == nil`) so public `/health` floods cannot trip
    /// Fly liveness checks.
    private func allowHealthRequest(_ request: HTTPRequest, now: Date) -> Bool {
        if trustFlyClientIP && request.header("fly-client-ip") == nil {
            return true
        }
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: healthPerIPCapacity,
                globalCapacity: healthGlobalCapacity,
                ipBuckets: &healthIPBuckets,
                globalBucketStorage: &healthGlobalBucket,
                now: now
            )
        }
    }

    private func resolveHealthPubkeyCounts(now: Date) -> (registered: Int, owned: Int) {
        let registered = store.pubkeyCount
        let storeGen = store.pubkeyGeneration
        if let cached = guardLock.withLock({ cachedHealthCounts }),
           cached.storeGen == storeGen,
           cached.registered == registered,
           abs(now.timeIntervalSince(cached.cachedAt)) < Self.healthCacheTTLSeconds {
            return (cached.registered, cached.owned)
        }

        let counts: (registered: Int, owned: Int)
        if let pubkeyCountsProvider {
            counts = pubkeyCountsProvider()
        } else if let ownedPubkeyCountProvider {
            counts = (registered, ownedPubkeyCountProvider())
        } else {
            counts = (registered, registered)
        }

        let latestGen = store.pubkeyGeneration
        guardLock.withLock {
            cachedHealthCounts = (
                storeGen: latestGen,
                cachedAt: now,
                registered: counts.registered,
                owned: counts.owned
            )
        }
        return counts
    }

    private func pruneExpiredNIP98Locked(cutoff: Date, now: Date) {
        lastNIP98PruneAt = now
        var expired: [String] = []
        for (id, ts) in seenNIP98EventIDs where ts < cutoff {
            expired.append(id)
        }
        for id in expired {
            seenNIP98EventIDs.removeValue(forKey: id)
        }
    }

    private func recordNIP98EventIfFresh(_ eventID: String, now: Date) -> Bool {
        guardLock.withLock {
            let cutoff = now.addingTimeInterval(-Self.nip98ReplayTTLSeconds)
            if let seenAt = seenNIP98EventIDs[eventID], seenAt >= cutoff {
                return false
            }
            if seenNIP98EventIDs.count > Self.maxSeenNIP98Events / 2 {
                let pruneDue = lastNIP98PruneAt.map { abs(now.timeIntervalSince($0)) >= Self.nip98PruneMinIntervalSeconds } ?? true
                if pruneDue {
                    pruneExpiredNIP98Locked(cutoff: cutoff, now: now)
                }
            }
            if seenNIP98EventIDs.count >= Self.maxSeenNIP98Events {
                pruneExpiredNIP98Locked(cutoff: cutoff, now: now)
                if seenNIP98EventIDs.count >= Self.maxSeenNIP98Events {
                    let oldest = seenNIP98EventIDs.sorted { $0.value < $1.value }.prefix(Self.maxSeenNIP98Events / 4)
                    for (id, _) in oldest { seenNIP98EventIDs.removeValue(forKey: id) }
                }
            }
            seenNIP98EventIDs[eventID] = now
            return true
        }
    }

    func allowRateLimited(bucketKey: String, limitPerMinute: Int, now: Date) -> Bool {
        guardLock.withLock {
            let cutoff = now.addingTimeInterval(-60)
            let existing = rateBuckets[bucketKey]
            var timestamps = (existing?.timestamps ?? []).filter { $0 > cutoff }
            guard timestamps.count < limitPerMinute else {
                rateBuckets[bucketKey] = RateBucket(
                    timestamps: timestamps,
                    limitPerMinute: limitPerMinute,
                    lastSeen: now
                )
                return false
            }
            timestamps.append(now)
            if existing == nil && rateBuckets.count >= maxRateBuckets {
                rateBuckets = rateBuckets.compactMapValues { bucket in
                    let active = bucket.timestamps.filter { $0 > cutoff }
                    guard !active.isEmpty else { return nil }
                    return RateBucket(
                        timestamps: active,
                        limitPerMinute: bucket.limitPerMinute,
                        lastSeen: bucket.lastSeen
                    )
                }
                if rateBuckets.count >= maxRateBuckets {
                    // Never reset an active quota just to admit a new key.
                    let evictCount = max(1, rateBuckets.count / 4)
                    let victims = rateBuckets
                        .filter { !$0.value.isSaturated }
                        .sorted { $0.value.lastSeen < $1.value.lastSeen }
                        .prefix(evictCount)
                    guard !victims.isEmpty else { return false }
                    for (key, _) in victims {
                        rateBuckets.removeValue(forKey: key)
                    }
                }
            }
            rateBuckets[bucketKey] = RateBucket(
                timestamps: timestamps,
                limitPerMinute: limitPerMinute,
                lastSeen: now
            )
            return true
        }
    }

    /// Validates an APNs hex device token across BOTH public (`/v1/*`) and internal (`/internal/*`)
    /// endpoints (`>= 64` and `<= 256` hex chars) so public writes can never fail peer replication.
    private static func isValidDeviceToken(_ token: String) -> Bool {
        guard token.utf8.count >= 64, token.utf8.count <= 256 else { return false }
        return token.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    private static func isValidInternalDeviceToken(_ token: String) -> Bool {
        isValidDeviceToken(token)
    }

    private static func isValidPubkeyHex(_ pubkey: String) -> Bool {
        guard pubkey.utf8.count == 64 else { return false }
        return pubkey.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    /// Sanitizes an inbound `/internal/sync` snapshot before merging into local state so
    /// untrusted/malformed tokens, bundle IDs, pubkeys, or oversized platform strings cannot
    /// bypass validation enforced on `/internal/register`.
    private func sanitizedSyncSnapshot(_ snapshot: RegistrationSnapshot) -> RegistrationSnapshot {
        guard !snapshot.devicesByPubkey.isEmpty else {
            return snapshot
        }
        var cleanDevicesByPubkey: [String: [DeviceRegistration]] = [:]
        cleanDevicesByPubkey.reserveCapacity(snapshot.devicesByPubkey.count)
        for (rawPubkey, devices) in snapshot.devicesByPubkey {
            let cleanPubkey = rawPubkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.isValidPubkeyHex(cleanPubkey) else { continue }
            var cleanDevices: [DeviceRegistration] = []
            cleanDevices.reserveCapacity(devices.count)
            for device in devices {
                let cleanToken = device.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard Self.isValidInternalDeviceToken(cleanToken) else { continue }
                let resolvedBundleID: String?
                if let rawBundle = device.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBundle.isEmpty {
                    guard APNSClient.isValidBundleID(rawBundle), allowedBundleIDs.contains(rawBundle) else {
                        continue
                    }
                    resolvedBundleID = rawBundle
                } else {
                    resolvedBundleID = nil
                }
                cleanDevices.append(DeviceRegistration(
                    token: cleanToken,
                    platform: Self.normalizedPlatform(device.platform),
                    bundleID: resolvedBundleID,
                    sandbox: device.sandbox,
                    silentOnly: device.silentOnly,
                    updatedAt: device.updatedAt
                ))
            }
            if !cleanDevices.isEmpty {
                cleanDevicesByPubkey[cleanPubkey, default: []].append(contentsOf: cleanDevices)
            }
        }
        return RegistrationSnapshot(
            devicesByPubkey: cleanDevicesByPubkey,
            tombstones: snapshot.tombstones,
            seenEventIDs: snapshot.seenEventIDs
        )
    }

    public func handle(_ request: HTTPRequest, now: Date = Date()) async -> HTTPResponse {
        if request.header("transfer-encoding") != nil {
            return HTTPResponse(statusCode: 400, json: ["error": "Transfer-Encoding is not supported."])
        }

        switch (request.method.uppercased(), request.path) {
        case ("GET", "/health"):
            guard allowHealthRequest(request, now: now) else {
                return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
            }
            let counts = resolveHealthPubkeyCounts(now: now)
            let relays = relayCountProvider()
            let connectedRelays = connectedRelayCountProvider?() ?? relays
            var health: [String: Any] = [
                "ok": true,
                "registered_pubkeys": counts.registered,
                "owned_pubkeys": counts.owned,
                "cluster_peers": clusterPeerCountProvider(),
                "relays": relays,
                "connected_relays": connectedRelays
            ]
            if let region, !region.isEmpty {
                health["region"] = region
            }
            return HTTPResponse(statusCode: 200, json: health)

        case ("POST", "/v1/register"):
            guard routeScope != .internalOnly else {
                return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
            }
            return handleRegister(request, now: now)

        case ("POST", "/v1/unregister"):
            guard routeScope != .internalOnly else {
                return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
            }
            return handleUnregister(request, now: now)

        case ("POST", "/v1/test-push"):
            guard routeScope != .internalOnly else {
                return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
            }
            return await handleTestPush(request, now: now)

        case ("POST", "/internal/register"):
            guard routeScope != .publicOnly else {
                return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
            }
            return handleInternalRegister(request, now: now)

        case ("POST", "/internal/unregister"):
            guard routeScope != .publicOnly else {
                return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
            }
            return handleInternalUnregister(request, now: now)

        case ("POST", "/internal/sync"):
            guard routeScope != .publicOnly else {
                return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
            }
            return handleInternalSync(request, now: now)

        default:
            return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
        }
    }

    private func verifyInternalAuth(_ request: HTTPRequest) -> HTTPResponse? {
        guard let expectedToken = clusterAuthToken, !expectedToken.isEmpty else {
            return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
        }
        // Fly's public edge proxy always injects `Fly-Client-IP` on external internet traffic;
        // peer-to-peer 6PN traffic bypasses the proxy and never carries this header.
        if request.header("fly-client-ip") != nil {
            return HTTPResponse(statusCode: 403, json: ["error": "Internal endpoints are private to 6PN peers."])
        }
        guard let provided = request.header(ClusterAuth.headerName),
              ClusterAuth.constantTimeEqual(provided, expectedToken) else {
            return HTTPResponse(statusCode: 401, json: ["error": "Invalid cluster auth token."])
        }
        return nil
    }

    private func handleInternalRegister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        if let authError = verifyInternalAuth(request) { return authError }
        guard let payload = try? JSONDecoder().decode(ClusterRegisterPayload.self, from: request.body) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid internal register payload."])
        }
        let cleanPubkey = payload.pubkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidPubkeyHex(cleanPubkey) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid pubkey format."])
        }
        let cleanToken = payload.device.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidInternalDeviceToken(cleanToken) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid APNs device token format."])
        }
        let resolvedBundleID: String?
        if let rawBundle = payload.device.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBundle.isEmpty {
            guard APNSClient.isValidBundleID(rawBundle), allowedBundleIDs.contains(rawBundle) else {
                return HTTPResponse(statusCode: 400, json: ["error": "Unsupported bundle_id."])
            }
            resolvedBundleID = rawBundle
        } else {
            resolvedBundleID = nil
        }
        let sanitizedDevice = DeviceRegistration(
            token: cleanToken,
            platform: Self.normalizedPlatform(payload.device.platform),
            bundleID: resolvedBundleID,
            sandbox: payload.device.sandbox,
            silentOnly: payload.device.silentOnly,
            updatedAt: payload.device.updatedAt
        )
        let outcome = store.applyRemoteRegisterDetailed(pubkeyHex: cleanPubkey, device: sanitizedDevice, now: now)
        if outcome.pubkeySetChanged {
            onSubscriptionsChanged()
        }
        if outcome.capacityRejected {
            return HTTPResponse(statusCode: 200, json: ["ok": true, "capacity_rejected": true])
        }
        return HTTPResponse(statusCode: 200, json: ["ok": true])
    }

    private func handleInternalUnregister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        if let authError = verifyInternalAuth(request) { return authError }
        guard let payload = try? JSONDecoder().decode(ClusterUnregisterPayload.self, from: request.body) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid internal unregister payload."])
        }
        let cleanPubkey = payload.pubkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidPubkeyHex(cleanPubkey) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid pubkey format."])
        }
        let cleanToken = payload.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidInternalDeviceToken(cleanToken) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid APNs device token format."])
        }
        if store.applyRemoteUnregister(
            pubkeyHex: cleanPubkey,
            token: cleanToken,
            deletedAt: payload.deletedAt,
            now: now
        ) {
            onSubscriptionsChanged()
        }
        return HTTPResponse(statusCode: 200, json: ["ok": true])
    }

    private func handleInternalSync(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        if let authError = verifyInternalAuth(request) { return authError }
        let decoder = JSONDecoder()

        // 1. Modern paginated JSON envelope (`ClusterSyncRequest`).
        if !request.body.isEmpty,
           let syncReq = try? decoder.decode(ClusterSyncRequest.self, from: request.body),
           syncReq.paginated {
            var mergeCapacityRejected = false
            if let pushSnapshot = syncReq.pushSnapshot, !pushSnapshot.isEmpty {
                let sanitized = sanitizedSyncSnapshot(pushSnapshot)
                if !sanitized.isEmpty {
                    let outcome = store.mergeDetailed(snapshot: sanitized, now: now)
                    if outcome.pubkeySetChanged {
                        onSubscriptionsChanged()
                    }
                    if outcome.capacityRejected {
                        mergeCapacityRejected = true
                    }
                }
            }
            if !syncReq.pull {
                let isPushOnlyAck = syncReq.pushSnapshot != nil
                let ack = ClusterSyncResponse(
                    digests: isPushOnlyAck ? nil : store.syncDigests(now: now),
                    devicesCapacityRejected: mergeCapacityRejected ? true : nil
                )
                let body = (try? JSONEncoder().encode(ack))
                    ?? Data(#"{"devicesByPubkey":{},"tombstones":{},"seenEventIDs":{}}"#.utf8)
                return HTTPResponse(statusCode: 200, body: body)
            }
            let pageLimit = syncReq.limit ?? RegistrationStore.defaultSyncPageLimit
            let (_, encoded) = store.snapshotPage(
                cursor: syncReq.cursor,
                limit: pageLimit,
                includeDevices: syncReq.includeDevices ?? true,
                includeTombstones: syncReq.includeTombstones ?? true,
                includeSeenEvents: syncReq.includeSeenEvents ?? true,
                seenSince: syncReq.seenSince,
                includeDigests: syncReq.cursor == nil,
                devicesCapacityRejected: mergeCapacityRejected ? true : nil,
                now: now
            )
            return HTTPResponse(statusCode: 200, body: encoded)
        }

        // 2. Legacy / query-paginated body (`RegistrationSnapshot` or empty body).
        if !request.body.isEmpty {
            guard let remote = try? decoder.decode(RegistrationSnapshot.self, from: request.body) else {
                return HTTPResponse(statusCode: 400, json: ["error": "Invalid snapshot payload."])
            }
            let sanitized = sanitizedSyncSnapshot(remote)
            if !sanitized.isEmpty && store.merge(snapshot: sanitized, now: now) {
                onSubscriptionsChanged()
            }
        }

        let queryLimitRaw = request.queryParam("limit")
        let hasPaginationQuery = queryLimitRaw != nil
            || request.queryParam("paginated") == "1"
            || request.queryParam("after_pubkey") != nil
            || request.queryParam("after_tombstone") != nil
            || request.queryParam("after_seen_event") != nil

        if hasPaginationQuery {
            let limit = queryLimitRaw.flatMap(Int.init) ?? RegistrationStore.defaultSyncPageLimit
            let cursor = ClusterSyncCursor(
                afterPubkey: request.queryParam("after_pubkey"),
                pubkeysExhausted: request.queryParam("pubkeys_exhausted") == "1",
                afterTombstone: request.queryParam("after_tombstone"),
                tombstonesExhausted: request.queryParam("tombstones_exhausted") == "1",
                afterSeenEvent: request.queryParam("after_seen_event"),
                seenEventsExhausted: request.queryParam("seen_events_exhausted") == "1"
            )
            let (_, encoded) = store.snapshotPage(cursor: cursor, limit: limit, now: now)
            return HTTPResponse(statusCode: 200, body: encoded)
        }

        let merged = store.snapshot(now: now)
        if let encoded = try? JSONEncoder().encode(merged),
           encoded.count <= Self.maxLegacySyncResponseBytes {
            return HTTPResponse(statusCode: 200, body: encoded)
        }
        // Fallback safety cap: never emit a >4 MiB response body even to an unpaginated caller.
        let (_, safePage) = store.snapshotPage(
            cursor: nil,
            limit: RegistrationStore.defaultSyncPageLimit,
            now: now
        )
        return HTTPResponse(statusCode: 200, body: safePage)
    }

    /// Clients send only "ios" or "macos". Storing a fixed name keeps a request
    /// from parking up to the body cap per registration in memory and on disk.
    static func normalizedPlatform(_ raw: String?) -> String {
        raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "macos" ? "macos" : "ios"
    }

    private func handleRegister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        guard allowPreAuthRequest(request, now: now) else {
            return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
        }
        let verified: NIP98Verifier.VerifiedAuth
        do {
            verified = try NIP98Verifier.verifyDetailed(
                authorizationHeader: request.header("authorization"),
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: allowedOrigins,
                requestHost: request.header("host"),
                requestBody: request.body,
                requirePayloadHash: true,
                now: now
            )
        } catch {
            return HTTPResponse(statusCode: 401, json: ["error": error.localizedDescription])
        }
        guard recordNIP98EventIfFresh(verified.eventID, now: now) else {
            return HTTPResponse(statusCode: 401, json: ["error": "Replayed NIP-98 authorization event."])
        }
        let authPubkey = verified.pubkey
        guard allowRateLimited(bucketKey: "reg:\(authPubkey)", limitPerMinute: maxRequestsPerMinutePerPubkey, now: now) else {
            return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
        }

        struct RegisterBody: Decodable {
            let platform: String?
            let token: String
            let pubkey: String
            let bundle_id: String?
            let sandbox: Bool?
            let silent_only: Bool?
        }

        guard let payload = try? JSONDecoder().decode(RegisterBody.self, from: request.body),
              payload.pubkey.lowercased() == authPubkey else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid registration body or pubkey mismatch."])
        }

        let cleanToken = payload.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidDeviceToken(cleanToken) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid APNs device token format."])
        }
        let resolvedBundleID: String?
        if let rawBundle = payload.bundle_id?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBundle.isEmpty {
            guard APNSClient.isValidBundleID(rawBundle), allowedBundleIDs.contains(rawBundle) else {
                return HTTPResponse(statusCode: 400, json: ["error": "Unsupported bundle_id."])
            }
            resolvedBundleID = rawBundle
        } else {
            resolvedBundleID = nil
        }
        let device = DeviceRegistration(
            token: cleanToken,
            platform: Self.normalizedPlatform(payload.platform),
            bundleID: resolvedBundleID,
            sandbox: payload.sandbox ?? false,
            silentOnly: payload.silent_only ?? false,
            updatedAt: now
        )
        let isExistingPubkey = store.hasPubkey(authPubkey, now: now)
        if !isExistingPubkey {
            if minRegisterPoWBits > 0,
               Self.leadingZeroBits(hex: verified.eventID) < minRegisterPoWBits {
                return HTTPResponse(statusCode: 400, json: ["error": "Registration requires NIP-13 proof of work."])
            }
            guard allowNewPubkeyRegistration(request, now: now) else {
                return HTTPResponse(statusCode: 429, json: ["error": "New registration rate limit exceeded."])
            }
        }
        let isNew: Bool
        let storedDevice: DeviceRegistration
        switch store.registerChecked(pubkeyHex: authPubkey, device: device, now: now) {
        case .capacityReached:
            return HTTPResponse(statusCode: 503, json: ["error": "Gateway registration capacity reached."])
        case .tokenLimitReached:
            return HTTPResponse(statusCode: 429, json: ["error": "Device token registration limit reached."])
        case .registered(let registeredAsNew, let effectiveDevice):
            isNew = registeredAsNew
            storedDevice = effectiveDevice
        }
        onRegisterReplicated?(authPubkey, storedDevice)
        if isNew {
            onSubscriptionsChanged()
        }
        print("POST /v1/register -> 200 (sandbox=\(device.sandbox), registered=\(store.pubkeyCount))")
        return HTTPResponse(statusCode: 200, json: ["ok": true, "sandbox": device.sandbox])
    }

    private func handleUnregister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        guard allowPreAuthRequest(request, now: now) else {
            return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
        }
        let verified: NIP98Verifier.VerifiedAuth
        do {
            verified = try NIP98Verifier.verifyDetailed(
                authorizationHeader: request.header("authorization"),
                expectedMethod: "POST",
                expectedPath: "/v1/unregister",
                allowedOrigins: allowedOrigins,
                requestHost: request.header("host"),
                requestBody: request.body,
                requirePayloadHash: true,
                now: now
            )
        } catch {
            return HTTPResponse(statusCode: 401, json: ["error": error.localizedDescription])
        }
        guard recordNIP98EventIfFresh(verified.eventID, now: now) else {
            return HTTPResponse(statusCode: 401, json: ["error": "Replayed NIP-98 authorization event."])
        }
        let authPubkey = verified.pubkey
        guard allowRateLimited(bucketKey: "unreg:\(authPubkey)", limitPerMinute: maxRequestsPerMinutePerPubkey, now: now) else {
            return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
        }

        struct UnregisterBody: Decodable {
            let token: String
            let pubkey: String
        }
        guard let payload = try? JSONDecoder().decode(UnregisterBody.self, from: request.body),
              payload.pubkey.lowercased() == authPubkey else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid unregister body."])
        }
        let cleanToken = payload.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidDeviceToken(cleanToken) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid APNs device token format."])
        }

        let removed = store.unregister(pubkeyHex: authPubkey, token: cleanToken, now: now)
        // Always replicate the tombstone even if this region did not yet hold the registration.
        onUnregisterReplicated?(authPubkey, cleanToken, now)
        if removed {
            onSubscriptionsChanged()
        }
        return HTTPResponse(statusCode: 200, json: ["ok": true])
    }

    private func handleTestPush(_ request: HTTPRequest, now: Date) async -> HTTPResponse {
        guard allowPreAuthRequest(request, now: now) else {
            return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
        }
        let verified: NIP98Verifier.VerifiedAuth
        do {
            verified = try NIP98Verifier.verifyDetailed(
                authorizationHeader: request.header("authorization"),
                expectedMethod: "POST",
                expectedPath: "/v1/test-push",
                allowedOrigins: allowedOrigins,
                requestHost: request.header("host"),
                requestBody: request.body,
                requirePayloadHash: true,
                now: now
            )
        } catch {
            return HTTPResponse(statusCode: 401, json: ["error": error.localizedDescription])
        }
        guard recordNIP98EventIfFresh(verified.eventID, now: now) else {
            return HTTPResponse(statusCode: 401, json: ["error": "Replayed NIP-98 authorization event."])
        }
        let authPubkey = verified.pubkey
        guard allowRateLimited(bucketKey: "test:\(authPubkey)", limitPerMinute: maxTestPushesPerMinutePerPubkey, now: now) else {
            return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
        }

        let devices = store.devices(forPubkeyHex: authPubkey, now: now)
        guard !devices.isEmpty else {
            return HTTPResponse(statusCode: 404, json: ["error": "No registered device for this pubkey."])
        }

        var delivered = 0
        var lastError: String?
        var invalidatedAnyToken = false
        for device in devices {
            do {
                let res = try await apns.sendWakeup(
                    deviceToken: device.token,
                    bundleID: device.bundleID,
                    sandbox: device.sandbox,
                    silentOnly: device.silentOnly,
                    eventID: "test-push",
                    now: now
                )
                switch res {
                case .delivered:
                    delivered += 1
                case .invalidToken(let reason):
                    lastError = reason
                    store.unregister(pubkeyHex: authPubkey, token: device.token, now: now)
                    onUnregisterReplicated?(authPubkey, device.token, now)
                    invalidatedAnyToken = true
                case .failed(let code, let reason):
                    lastError = "APNs \(code): \(reason)"
                }
            } catch {
                lastError = error.localizedDescription
            }
        }
        if invalidatedAnyToken {
            onSubscriptionsChanged()
        }
        if delivered > 0 {
            return HTTPResponse(statusCode: 200, json: ["ok": true, "delivered": delivered])
        }
        return HTTPResponse(statusCode: 502, json: ["ok": false, "error": lastError ?? "APNs delivery failed"])
    }

    internal enum HeaderParseError: Error, Equatable, Sendable {
        case malformed
        case unsupportedHTTPVersion
    }

    private static func isHTTPTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, // 0-9
             0x41...0x5A, // A-Z
             0x61...0x7A, // a-z
             0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, // ! # $ % & ' * +
             0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:       // - . ^ _ ` | ~
            return true
        default:
            return false
        }
    }

    private static func isAllowedHeaderValueByte(_ byte: UInt8) -> Bool {
        // RFC 9110 §5.5: HTAB (0x09), SP (0x20), VCHAR (0x21..0x7E), obs-text (0x80..0xFF).
        byte == 0x09 || (byte >= 0x20 && byte != 0x7F)
    }

    private static func isSyntacticHTTPVersion(_ version: String) -> Bool {
        let bytes = Array(version.utf8)
        // "HTTP/" DIGIT ("." DIGIT)?
        guard bytes.count == 6 || bytes.count == 8,
              bytes[0] == 0x48, bytes[1] == 0x54, bytes[2] == 0x54, bytes[3] == 0x50, bytes[4] == 0x2F,
              bytes[5] >= 0x30 && bytes[5] <= 0x39 else {
            return false
        }
        if bytes.count == 6 {
            return true
        }
        return bytes[6] == 0x2E && bytes[7] >= 0x30 && bytes[7] <= 0x39
    }

    private static func splitStrictCRLF(_ text: String) -> [String]? {
        let bytes = Array(text.utf8)
        var lines: [String] = []
        var start = 0
        var idx = 0
        while idx < bytes.count {
            let byte = bytes[idx]
            if byte == 0x0D {
                guard idx + 1 < bytes.count, bytes[idx + 1] == 0x0A else {
                    return nil
                }
                guard let line = String(bytes: bytes[start..<idx], encoding: .utf8) else {
                    return nil
                }
                lines.append(line)
                idx += 2
                start = idx
            } else if byte == 0x0A {
                return nil
            } else {
                idx += 1
            }
        }
        guard let tail = String(bytes: bytes[start..<bytes.count], encoding: .utf8) else {
            return nil
        }
        lines.append(tail)
        return lines
    }

    private static func trimOWS(_ substring: Substring) -> String {
        let bytes = Array(substring.utf8)
        var low = 0
        var high = bytes.count
        while low < high && (bytes[low] == 0x20 || bytes[low] == 0x09) {
            low += 1
        }
        while high > low && (bytes[high - 1] == 0x20 || bytes[high - 1] == 0x09) {
            high -= 1
        }
        return String(bytes: bytes[low..<high], encoding: .utf8) ?? ""
    }

    /// Validates raw HTTP/1.1 headers against RFC 9112 request-smuggling and header-ambiguity vectors:
    /// - Enforces strict CRLF framing (rejecting bare CR or LF).
    /// - Enforces an exact 3-token RFC 9112 request-line (`METHOD SP TARGET SP HTTP/1.0|HTTP/1.1`).
    /// - Rejects obs-fold and any whitespace around header field names (RFC 9112 §5.1).
    /// - Rejects any `Transfer-Encoding` header (chunked smuggling / TE.CL desync).
    /// - Rejects duplicate `Host`, `Authorization`, `X-Cluster-Auth`, or `Fly-Client-IP` headers.
    public static func validateRawHeaderText(_ headerText: String) -> Bool {
        parseHeaderBlock(headerText) != nil
    }

    /// Parses and validates an HTTP/1.x header block per RFC 9112 in a single pass.
    internal static func parseHeaderBlockResult(_ headerText: String) -> Result<ParsedHeaderBlock, HeaderParseError> {
        guard let lines = splitStrictCRLF(headerText),
              let requestLine = lines.first,
              !requestLine.isEmpty,
              requestLine.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            return .failure(.malformed)
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return .failure(.malformed)
        }
        let method = String(parts[0])
        let fullTarget = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty,
              method.utf8.allSatisfy(isHTTPTokenByte),
              !fullTarget.isEmpty,
              fullTarget.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            return .failure(.malformed)
        }
        if version != "HTTP/1.1" && version != "HTTP/1.0" {
            if isSyntacticHTTPVersion(version) {
                return .failure(.unsupportedHTTPVersion)
            }
            return .failure(.malformed)
        }

        let targetPieces = fullTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = targetPieces.first.map(String.init) ?? fullTarget
        let query: String? = targetPieces.count > 1 ? String(targetPieces[1]) : nil

        var headers: [String: String] = [:]
        var hostCount = 0
        var authCount = 0
        var clusterAuthCount = 0
        var flyClientIPCount = 0
        var parsedContentLength: Int?

        for line in lines.dropFirst() {
            guard !line.isEmpty else { return .failure(.malformed) }
            guard let colon = line.firstIndex(of: ":") else { return .failure(.malformed) }
            let rawName = line[..<colon]
            // RFC 9112 §5.1: reject obs-fold and any whitespace around field-name.
            guard !rawName.isEmpty, rawName.utf8.allSatisfy(isHTTPTokenByte) else {
                return .failure(.malformed)
            }
            let rawValue = line[line.index(after: colon)...]
            guard rawValue.utf8.allSatisfy(isAllowedHeaderValueByte) else {
                return .failure(.malformed)
            }
            let name = String(rawName).lowercased()
            let value = trimOWS(rawValue)
            switch name {
            case "transfer-encoding":
                return .failure(.malformed)
            case "host":
                hostCount += 1
                if hostCount > 1 { return .failure(.malformed) }
            case "authorization":
                authCount += 1
                if authCount > 1 { return .failure(.malformed) }
            case ClusterAuth.headerName:
                clusterAuthCount += 1
                if clusterAuthCount > 1 { return .failure(.malformed) }
            case "fly-client-ip":
                flyClientIPCount += 1
                if flyClientIPCount > 1 { return .failure(.malformed) }
            case "content-length":
                guard !value.isEmpty,
                      value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let val = Int(value),
                      val >= 0 else {
                    return .failure(.malformed)
                }
                if let existing = parsedContentLength, existing != val {
                    return .failure(.malformed)
                }
                parsedContentLength = val
            default:
                break
            }
            headers[name] = value
        }

        return .success(ParsedHeaderBlock(
            method: method,
            path: path,
            query: query,
            headers: headers,
            contentLength: parsedContentLength
        ))
    }

    /// Parses and validates an HTTP/1.1 header block in a single pass (used by both
    /// `POSIXHTTPServer.readHTTPRequest` and `parseHTTPRequest`).
    internal static func parseHeaderBlock(_ headerText: String) -> ParsedHeaderBlock? {
        if case .success(let parsed) = parseHeaderBlockResult(headerText) {
            return parsed
        }
        return nil
    }

    /// Parses a raw HTTP/1.1 request buffer.
    public static func parseHTTPRequest(_ raw: Data, remoteAddress: String? = nil) -> HTTPRequest? {
        guard let headerRange = raw.range(of: Data("\r\n\r\n".utf8)),
              let headerString = String(data: raw[..<headerRange.lowerBound], encoding: .utf8),
              let parsed = parseHeaderBlock(headerString) else {
            return nil
        }

        let body = Data(raw[headerRange.upperBound...])
        return HTTPRequest(
            method: parsed.method,
            path: parsed.path,
            headers: parsed.headers,
            body: body,
            remoteAddress: remoteAddress,
            query: parsed.query
        )
    }
}

public final class POSIXHTTPServer: @unchecked Sendable {
    internal final class ConnectionLimiter: @unchecked Sendable {
        private let lock = NSLock()
        private let maxTotal: Int
        private let maxPerIP: Int
        private var totalActive = 0
        private var activeByIP: [String: Int] = [:]

        init(maxTotal: Int, maxPerIP: Int) {
            self.maxTotal = max(1, maxTotal)
            self.maxPerIP = max(1, maxPerIP)
        }

        func tryAcquire(ip: String) -> Bool {
            lock.withLock {
                guard totalActive < maxTotal else { return false }
                let ipCount = activeByIP[ip, default: 0]
                guard ipCount < maxPerIP else { return false }
                totalActive += 1
                activeByIP[ip] = ipCount + 1
                return true
            }
        }

        /// Admits a socket against the global connection cap when running behind a trusted
        /// reverse proxy (where all external sockets share `fly-proxy`'s peer IP until the
        /// `Fly-Client-IP` header is read).
        func tryAcquireGlobal() -> Bool {
            lock.withLock {
                guard totalActive < maxTotal else { return false }
                totalActive += 1
                return true
            }
        }

        /// Enforces the per-client-IP cap once `Fly-Client-IP` (or direct peer IP) is resolved.
        func tryBindIP(_ ip: String) -> Bool {
            lock.withLock {
                let ipCount = activeByIP[ip, default: 0]
                guard ipCount < maxPerIP else { return false }
                activeByIP[ip] = ipCount + 1
                return true
            }
        }

        func release(ip: String?) {
            lock.withLock {
                if totalActive > 0 {
                    totalActive -= 1
                }
                if let ip, let count = activeByIP[ip] {
                    if count <= 1 {
                        activeByIP.removeValue(forKey: ip)
                    } else {
                        activeByIP[ip] = count - 1
                    }
                }
            }
        }

        var activeTotalCount: Int {
            lock.withLock { totalActive }
        }

        func activeCount(forIP ip: String) -> Int {
            lock.withLock { activeByIP[ip, default: 0] }
        }
    }

    /// Bounded concurrent work dispatcher preventing blocking POSIX `poll()` / `send()`
    /// operations from exhausting Linux's 64-thread `swift-corelibs-libdispatch` worker pool.
    internal final class BoundedWorkDispatcher: @unchecked Sendable {
        private let lock = NSLock()
        private let queue: DispatchQueue
        public let maxConcurrency: Int
        private var activeWorkers = 0
        private var pending: [@Sendable () -> Void] = []

        init(queue: DispatchQueue, maxConcurrency: Int) {
            self.queue = queue
            self.maxConcurrency = max(1, maxConcurrency)
        }

        func submit(_ work: @escaping @Sendable () -> Void) {
            let shouldSpawn: Bool = lock.withLock {
                pending.append(work)
                guard activeWorkers < maxConcurrency else { return false }
                activeWorkers += 1
                return true
            }
            if shouldSpawn {
                spawnWorker()
            }
        }

        private func spawnWorker() {
            queue.async { [self] in
                while true {
                    let nextWork: (@Sendable () -> Void)? = self.lock.withLock {
                        if self.pending.isEmpty {
                            self.activeWorkers -= 1
                            return nil
                        }
                        return self.pending.removeFirst()
                    }
                    guard let nextWork else { return }
                    nextWork()
                }
            }
        }

        var activeWorkerCount: Int {
            lock.withLock { activeWorkers }
        }
    }

    internal final class OneShotCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false
        private let action: @Sendable () -> Void

        init(_ action: @escaping @Sendable () -> Void) {
            self.action = action
        }

        func complete() {
            let shouldRun: Bool = lock.withLock {
                guard !completed else { return false }
                completed = true
                return true
            }
            if shouldRun {
                action()
            }
        }

        deinit {
            complete()
        }
    }

    internal final class InFlightTracker: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var count = 0

        func enter() -> OneShotCompletion {
            lock.withLock {
                count += 1
            }
            group.enter()
            return OneShotCompletion { [self] in
                self.lock.withLock {
                    if self.count > 0 {
                        self.count -= 1
                    }
                }
                self.group.leave()
            }
        }

        @discardableResult
        func wait(timeoutSeconds: TimeInterval) -> Bool {
            let clamped = max(0, timeoutSeconds)
            return group.wait(timeout: .now() + clamped) == .success
        }

        var activeCount: Int {
            lock.withLock { count }
        }
    }

    private struct QueuedReadConnection: Sendable {
        let fd: Int32
        let peerIP: String
        let alreadyBoundIP: Bool
        let acceptedAt: Date
        let headerBuffer: Data

        init(
            fd: Int32,
            peerIP: String,
            alreadyBoundIP: Bool,
            acceptedAt: Date,
            headerBuffer: Data = Data()
        ) {
            self.fd = fd
            self.peerIP = peerIP
            self.alreadyBoundIP = alreadyBoundIP
            self.acceptedAt = acceptedAt
            self.headerBuffer = headerBuffer
        }
    }

    private struct ReadPoolContext: @unchecked Sendable {
        let router: PushGatewayRouter
        let limiter: ConnectionLimiter
        let writeDispatcher: BoundedWorkDispatcher
        let inFlight: InFlightTracker
        let isStopping: @Sendable () -> Bool
    }

    /// Bounded reader pool that caps concurrent blocking `poll()` threads safely below
    /// Linux's 64-thread GCD limit, caps blocking pre-header waiters so slow or unbound
    /// proxy sockets cannot starve fast-lane ready readers, and prioritizes queued sockets
    /// with `POLLIN` bytes ready.
    private final class BoundedSocketReadPool: @unchecked Sendable {
        private enum PopDecision {
            case work(conn: QueuedReadConnection, canBlockForHeader: Bool, inFlightToken: OneShotCompletion)
            case scheduleRecheck
            case exit
        }

        private let lock = NSLock()
        private let queue: DispatchQueue
        let maxConcurrency: Int
        let maxPreHeaderWaiters: Int
        let readDeadlineSeconds: TimeInterval
        let idleReadTimeoutSeconds: TimeInterval
        private var activeWorkers = 0
        private var activePreHeaderWaiters = 0
        private var pending: [QueuedReadConnection] = []
        private var pollScratch: [pollfd] = []
        private var isDrainingForStop = false
        private var pendingCheckScheduled = false
        private var generation: UInt64 = 0

        init(
            queue: DispatchQueue,
            maxConcurrency: Int,
            maxPreHeaderWaiters: Int,
            readDeadlineSeconds: TimeInterval,
            idleReadTimeoutSeconds: TimeInterval
        ) {
            self.queue = queue
            self.maxConcurrency = max(1, maxConcurrency)
            self.maxPreHeaderWaiters = min(self.maxConcurrency, max(1, maxPreHeaderWaiters))
            self.readDeadlineSeconds = max(0.05, readDeadlineSeconds)
            self.idleReadTimeoutSeconds = max(0.05, idleReadTimeoutSeconds)
        }

        func resetForStart() {
            lock.withLock {
                isDrainingForStop = false
                pendingCheckScheduled = false
                generation &+= 1
            }
        }

        func drainAndCancelAll(limiter: ConnectionLimiter) {
            let dropped: [QueuedReadConnection] = lock.withLock {
                isDrainingForStop = true
                pendingCheckScheduled = false
                generation &+= 1
                let all = pending
                pending.removeAll()
                return all
            }
            for item in dropped {
                close(item.fd)
                limiter.release(ip: item.alreadyBoundIP ? item.peerIP : nil)
            }
        }

        @discardableResult
        func enqueue(_ conn: QueuedReadConnection, context: ReadPoolContext) -> Bool {
            let action: (rejected: Bool, spawn: Bool) = lock.withLock {
                if isDrainingForStop {
                    return (true, false)
                }
                pending.append(conn)
                guard activeWorkers < maxConcurrency else {
                    return (false, false)
                }
                activeWorkers += 1
                return (false, true)
            }
            if action.rejected {
                close(conn.fd)
                context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                return false
            }
            if action.spawn {
                spawnWorker(context: context)
            }
            return true
        }

        private func releasePreHeaderWaiter(context: ReadPoolContext) {
            let shouldSpawn: Bool = lock.withLock {
                if activePreHeaderWaiters > 0 {
                    activePreHeaderWaiters -= 1
                }
                guard !isDrainingForStop, !pending.isEmpty, activeWorkers < maxConcurrency else {
                    return false
                }
                activeWorkers += 1
                return true
            }
            if shouldSpawn {
                spawnWorker(context: context)
            }
        }

        private func requeueIncompleteHeader(_ conn: QueuedReadConnection, context: ReadPoolContext) {
            let action: (rejected: Bool, shouldSchedule: Bool) = lock.withLock {
                if isDrainingForStop {
                    return (true, false)
                }
                pending.append(conn)
                let schedule = !pendingCheckScheduled
                if schedule {
                    pendingCheckScheduled = true
                }
                return (false, schedule)
            }
            if action.rejected {
                close(conn.fd)
                context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                return
            }
            if action.shouldSchedule {
                schedulePendingRecheck(context: context)
            }
        }

        private func pollPendingLocked() -> Int32 {
            pollScratch.removeAll(keepingCapacity: true)
            pollScratch.reserveCapacity(pending.count)
            for conn in pending {
                pollScratch.append(pollfd(fd: conn.fd, events: Int16(POLLIN), revents: 0))
            }
            return pollScratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return poll(base, nfds_t(buf.count), 0)
            }
        }

        private func popNextDecisionLocked(
            inFlight: InFlightTracker
        ) -> (decision: PopDecision, expiredToClose: [QueuedReadConnection]) {
            if isDrainingForStop {
                activeWorkers -= 1
                return (.exit, [])
            }
            guard !pending.isEmpty else {
                activeWorkers -= 1
                return (.exit, [])
            }

            let now = Date()
            let headerTimeout = min(readDeadlineSeconds, idleReadTimeoutSeconds)
            let readyCount = pollPendingLocked()

            var selectedConn: QueuedReadConnection?
            var expiredToClose: [QueuedReadConnection] = []
            var kept: [QueuedReadConnection] = []
            kept.reserveCapacity(pending.count)

            for idx in pending.indices {
                let conn = pending[idx]
                let isReady = readyCount > 0 && pollScratch[idx].revents != 0
                if selectedConn == nil && isReady {
                    selectedConn = conn
                } else if !isReady && now.timeIntervalSince(conn.acceptedAt) >= headerTimeout {
                    expiredToClose.append(conn)
                } else {
                    kept.append(conn)
                }
            }
            pending = kept

            if let conn = selectedConn {
                let canBlock = activePreHeaderWaiters < maxPreHeaderWaiters
                if canBlock {
                    activePreHeaderWaiters += 1
                }
                let token = inFlight.enter()
                return (.work(conn: conn, canBlockForHeader: canBlock, inFlightToken: token), expiredToClose)
            }

            guard !pending.isEmpty else {
                activeWorkers -= 1
                return (.exit, expiredToClose)
            }

            if activePreHeaderWaiters < maxPreHeaderWaiters {
                let conn = pending.removeFirst()
                activePreHeaderWaiters += 1
                let token = inFlight.enter()
                return (.work(conn: conn, canBlockForHeader: true, inFlightToken: token), expiredToClose)
            }

            activeWorkers -= 1
            let shouldSchedule = !pendingCheckScheduled
            if shouldSchedule {
                pendingCheckScheduled = true
            }
            return (shouldSchedule ? .scheduleRecheck : .exit, expiredToClose)
        }

        private func schedulePendingRecheck(context: ReadPoolContext) {
            let expectedGen = lock.withLock { generation }
            queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                guard let self else { return }
                let result: (workersToSpawn: Int, expired: [QueuedReadConnection], reschedule: Bool) = self.lock.withLock {
                    self.pendingCheckScheduled = false
                    guard !self.isDrainingForStop, self.generation == expectedGen, !self.pending.isEmpty else {
                        return (0, [], false)
                    }

                    let now = Date()
                    let headerTimeout = min(self.readDeadlineSeconds, self.idleReadTimeoutSeconds)
                    let readyCount = self.pollPendingLocked()

                    var readySockets = 0
                    var expired: [QueuedReadConnection] = []
                    var kept: [QueuedReadConnection] = []
                    kept.reserveCapacity(self.pending.count)
                    for idx in self.pending.indices {
                        let conn = self.pending[idx]
                        let isReady = readyCount > 0 && self.pollScratch[idx].revents != 0
                        if isReady {
                            readySockets += 1
                            kept.append(conn)
                        } else if now.timeIntervalSince(conn.acceptedAt) >= headerTimeout {
                            expired.append(conn)
                        } else {
                            kept.append(conn)
                        }
                    }
                    self.pending = kept

                    guard !self.pending.isEmpty else {
                        return (0, expired, false)
                    }

                    let freeWaiterSlots = max(0, self.maxPreHeaderWaiters - self.activePreHeaderWaiters)
                    let dispatchable = max(readySockets, freeWaiterSlots)
                    let availableWorkers = max(0, self.maxConcurrency - self.activeWorkers)
                    let toSpawn = min(dispatchable, availableWorkers)
                    self.activeWorkers += toSpawn

                    let stillWaiting = self.pending.count > toSpawn
                    let shouldReschedule = stillWaiting && !self.pendingCheckScheduled
                    if shouldReschedule {
                        self.pendingCheckScheduled = true
                    }
                    return (toSpawn, expired, shouldReschedule)
                }

                for conn in result.expired {
                    close(conn.fd)
                    context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                }
                for _ in 0..<result.workersToSpawn {
                    self.spawnWorker(context: context)
                }
                if result.reschedule {
                    self.schedulePendingRecheck(context: context)
                }
            }
        }

        private func spawnWorker(context: ReadPoolContext) {
            queue.async { [self] in
                while true {
                    let (decision, expired) = self.lock.withLock {
                        self.popNextDecisionLocked(inFlight: context.inFlight)
                    }
                    for conn in expired {
                        close(conn.fd)
                        context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                    }
                    switch decision {
                    case .exit:
                        return
                    case .scheduleRecheck:
                        self.schedulePendingRecheck(context: context)
                        return
                    case .work(let nextConn, let canBlockForHeader, let inFlightToken):
                        let waiterRelease: OneShotCompletion? = canBlockForHeader
                            ? OneShotCompletion { [self] in
                                self.releasePreHeaderWaiter(context: context)
                            }
                            : nil
                        let elapsed = Date().timeIntervalSince(nextConn.acceptedAt)
                        let remaining = max(0.25, self.readDeadlineSeconds - elapsed)
                        let remainingHeader = max(
                            0.05,
                            min(self.readDeadlineSeconds, self.idleReadTimeoutSeconds) - elapsed
                        )
                        POSIXHTTPServer.processConnectionOnIOQueue(
                            fd: nextConn.fd,
                            peerIP: nextConn.peerIP,
                            router: context.router,
                            ioQueue: self.queue,
                            writeQueue: nil,
                            writeDispatcher: { work in context.writeDispatcher.submit(work) },
                            limiter: context.limiter,
                            alreadyBoundIP: nextConn.alreadyBoundIP,
                            readDeadlineSeconds: remaining,
                            idleReadTimeoutSeconds: min(remaining, self.idleReadTimeoutSeconds),
                            headerDeadlineSeconds: remainingHeader,
                            initialHeaderBuffer: nextConn.headerBuffer,
                            canBlockForHeader: canBlockForHeader,
                            isStopping: context.isStopping,
                            onPreHeaderFinished: { waiterRelease?.complete() },
                            onIncompleteHeader: { [self] partialHeader in
                                let parked = QueuedReadConnection(
                                    fd: nextConn.fd,
                                    peerIP: nextConn.peerIP,
                                    alreadyBoundIP: nextConn.alreadyBoundIP,
                                    acceptedAt: nextConn.acceptedAt,
                                    headerBuffer: partialHeader
                                )
                                self.requeueIncompleteHeader(parked, context: context)
                            },
                            onComplete: { inFlightToken.complete() }
                        )
                        waiterRelease?.complete()
                    }
                }
            }
        }
    }

    private static let fallbackWriteQueue = DispatchQueue(
        label: "chat.bitchat.push-gateway.http-write-fallback",
        attributes: .concurrent
    )

    private let port: UInt16
    private let bindHost: String?
    private let router: PushGatewayRouter
    private let stateLock = NSLock()
    private var serverFD: Int32 = -1
    private var actualBoundPort: UInt16 = 0
    private var isStopped = false
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-io", attributes: .concurrent)
    private let writeQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-write", attributes: .concurrent)
    private let acceptQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-accept")
    private let connectionLimiter: ConnectionLimiter
    private let readPool: BoundedSocketReadPool
    private let writeDispatcher: BoundedWorkDispatcher
    private let inFlightTracker = InFlightTracker()
    public let maxConnectionsPerIP: Int
    public let maxConcurrentReads: Int
    public let maxConcurrentWrites: Int
    public let shutdownDrainTimeoutSeconds: TimeInterval

    private static let maxPublicBodyBytes = 64 * 1024
    private static let maxInternalSyncBodyBytes = 4 * 1024 * 1024
    private static let maxHeaderBytes = 16 * 1024
    public static let defaultMaxConcurrentConnections = 256
    /// Strictly below both `defaultMaxConcurrentReads` (32) and `defaultMaxConcurrentWrites` (16)
    /// so a single IP cannot exhaust either worker pool.
    public static let defaultMaxConnectionsPerIP = 8
    /// Capped at half of Linux's 64-thread `swift-corelibs-libdispatch` pool so blocking
    /// `poll()` reads can never starve `writeQueue` or Swift Concurrency tasks.
    public static let defaultMaxConcurrentReads = 32
    public static let defaultMaxConcurrentWrites = 16
    public static let defaultReadDeadlineSeconds: TimeInterval = 5.0
    public static let defaultIdleReadTimeoutSeconds: TimeInterval = 2.0
    public static let defaultShutdownDrainTimeoutSeconds: TimeInterval = 5.0
    private static let minTrickleBodyBytesPerSecond: Double = 512.0
    private static let trickleGraceSeconds: TimeInterval = 1.0
    private static let totalReadDeadlineSeconds: TimeInterval = defaultReadDeadlineSeconds
    private static let totalWriteDeadlineSeconds: TimeInterval = 5.0

    /// Computes a safe default per-IP connection ceiling strictly bounded to at most half
    /// of both the read and write worker pools so a single client IP cannot starve either pool.
    public static func safeDefaultMaxConnectionsPerIP(
        maxConcurrentReads: Int,
        maxConcurrentWrites: Int,
        maxConcurrentConnections: Int = POSIXHTTPServer.defaultMaxConcurrentConnections
    ) -> Int {
        let effectiveTotal = max(1, maxConcurrentConnections)
        let effectiveReads = min(max(1, maxConcurrentReads), 48)
        let effectiveWrites = min(max(1, maxConcurrentWrites), 16)
        let workerHalfBound = max(1, min(effectiveReads / 2, effectiveWrites / 2))
        return min(effectiveTotal, min(defaultMaxConnectionsPerIP, workerHalfBound))
    }

    public init(
        port: UInt16,
        router: PushGatewayRouter,
        bindHost: String? = nil,
        maxConcurrentConnections: Int = POSIXHTTPServer.defaultMaxConcurrentConnections,
        maxConnectionsPerIP: Int? = nil,
        maxConcurrentReads: Int = POSIXHTTPServer.defaultMaxConcurrentReads,
        maxConcurrentWrites: Int = POSIXHTTPServer.defaultMaxConcurrentWrites,
        readDeadlineSeconds: TimeInterval = POSIXHTTPServer.defaultReadDeadlineSeconds,
        idleReadTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultIdleReadTimeoutSeconds,
        shutdownDrainTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultShutdownDrainTimeoutSeconds
    ) {
        let effectiveTotal = max(1, maxConcurrentConnections)
        let effectiveReads = min(max(1, maxConcurrentReads), 48)
        let effectiveWrites = min(max(1, maxConcurrentWrites), 16)
        let effectivePerIP: Int
        if let maxConnectionsPerIP {
            effectivePerIP = min(effectiveTotal, max(1, maxConnectionsPerIP))
        } else {
            effectivePerIP = Self.safeDefaultMaxConnectionsPerIP(
                maxConcurrentReads: effectiveReads,
                maxConcurrentWrites: effectiveWrites,
                maxConcurrentConnections: effectiveTotal
            )
        }
        self.port = port
        self.bindHost = bindHost?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? bindHost?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        self.router = router
        self.maxConnectionsPerIP = effectivePerIP
        self.maxConcurrentReads = effectiveReads
        self.maxConcurrentWrites = effectiveWrites
        self.shutdownDrainTimeoutSeconds = max(0, shutdownDrainTimeoutSeconds)
        self.connectionLimiter = ConnectionLimiter(
            maxTotal: effectiveTotal,
            maxPerIP: effectivePerIP
        )
        let maxPreHeaderWaiters = max(1, min(effectiveReads / 2, effectivePerIP))
        self.readPool = BoundedSocketReadPool(
            queue: ioQueue,
            maxConcurrency: effectiveReads,
            maxPreHeaderWaiters: maxPreHeaderWaiters,
            readDeadlineSeconds: readDeadlineSeconds,
            idleReadTimeoutSeconds: idleReadTimeoutSeconds
        )
        self.writeDispatcher = BoundedWorkDispatcher(
            queue: writeQueue,
            maxConcurrency: effectiveWrites
        )
    }

    internal var maxPreHeaderWaiters: Int {
        readPool.maxPreHeaderWaiters
    }

    internal var activeInFlightCount: Int {
        inFlightTracker.activeCount
    }

    internal var activeConnectionCount: Int {
        connectionLimiter.activeTotalCount
    }

    public var boundPort: UInt16 {
        stateLock.withLock { actualBoundPort }
    }

    public func startBlocking() throws {
        let fd = try startListening()
        acceptLoop(listenFD: fd)
    }

    /// Binds and listens synchronously (failing fast on port errors), then accepts
    /// connections asynchronously on a dedicated background queue.
    public func startInBackground() throws {
        let fd = try startListening()
        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        let fdToClose: Int32 = stateLock.withLock {
            isStopped = true
            let fd = serverFD
            serverFD = -1
            return fd
        }
        if fdToClose >= 0 {
            _ = shutdown(fdToClose, Int32(SHUT_RDWR))
            close(fdToClose)
        }
        readPool.drainAndCancelAll(limiter: connectionLimiter)
        _ = inFlightTracker.wait(timeoutSeconds: shutdownDrainTimeoutSeconds)
    }

    private func startListening() throws -> Int32 {
        readPool.resetForStart()
        let fd = try createListeningSocket(port: port, bindHost: bindHost)
        let resolvedPort = Self.queryBoundPort(fd: fd) ?? port
        stateLock.withLock {
            isStopped = false
            serverFD = fd
            actualBoundPort = resolvedPort
        }
        return fd
    }

    @discardableResult
    internal func acceptClientSocket(fd clientFD: Int32, peerIP: String, trustProxy: Bool? = nil) -> Bool {
        let useProxyMode = trustProxy ?? router.trustFlyClientIP
        let alreadyBoundIP: Bool
        if useProxyMode {
            // Behind Fly.io's edge proxy all public sockets share `fly-proxy`'s peer IP:
            // enforce the global socket ceiling now and bind per-client-IP concurrency
            // once the HTTP header block (`Fly-Client-IP`) has been read.
            guard connectionLimiter.tryAcquireGlobal() else {
                close(clientFD)
                return false
            }
            alreadyBoundIP = false
        } else {
            guard connectionLimiter.tryAcquire(ip: peerIP) else {
                // Shed excess global or per-IP connections immediately (Slowloris mitigation).
                close(clientFD)
                return false
            }
            alreadyBoundIP = true
        }

        Self.configureNoSigPipe(fd: clientFD)
        let flags = fcntl(clientFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
        }

        let context = ReadPoolContext(
            router: router,
            limiter: connectionLimiter,
            writeDispatcher: writeDispatcher,
            inFlight: inFlightTracker,
            isStopping: { [weak self] in
                guard let self else { return true }
                return self.stateLock.withLock { self.isStopped }
            }
        )
        return readPool.enqueue(
            QueuedReadConnection(
                fd: clientFD,
                peerIP: peerIP,
                alreadyBoundIP: alreadyBoundIP,
                acceptedAt: Date()
            ),
            context: context
        )
    }

    private func acceptLoop(listenFD: Int32) {
        let trustProxy = router.trustFlyClientIP
        while true {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                // Capture errno BEFORE locking so mutex/syscall side effects cannot clobber it.
                let err = errno
                if stateLock.withLock({ isStopped }) {
                    return
                }
                if err == EBADF || err == EINVAL {
                    return
                }
                if err == EMFILE || err == ENFILE {
                    // Brief sleep backoff prevents 100% CPU busy-spin on FD exhaustion.
                    usleep(50_000)
                }
                continue
            }
            let peerIP = Self.extractPeerIP(from: &clientAddr) ?? "unknown"
            acceptClientSocket(fd: clientFD, peerIP: peerIP, trustProxy: trustProxy)
        }
    }

    private static func queryBoundPort(fd: Int32) -> UInt16? {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let res = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard res == 0 else { return nil }
        if Int32(addr.ss_family) == AF_INET6 {
            let sin6 = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            }
            return UInt16(bigEndian: sin6.sin6_port)
        } else if Int32(addr.ss_family) == AF_INET {
            let sin4 = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            return UInt16(bigEndian: sin4.sin_port)
        }
        return nil
    }

    private static func extractPeerIP(from storage: inout sockaddr_storage) -> String? {
        let family = Int32(storage.ss_family)
        if family == AF_INET {
            var sin4 = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin4.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buffer).lowercased()
        } else if family == AF_INET6 {
            var sin6 = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            let ip = String(cString: buffer).lowercased()
            if ip.hasPrefix("::ffff:") {
                return String(ip.dropFirst("::ffff:".count))
            }
            return ip
        }
        return nil
    }

    private static func isIPv6UnavailableError(_ err: Int32) -> Bool {
        err == EAFNOSUPPORT || err == EPROTONOSUPPORT || err == EADDRNOTAVAIL
    }

    /// Creates a listening socket. When `bindHost` is `nil`, binds dual-stack IPv6 (`::` with
    /// `IPV6_V6ONLY = 0`) and falls back to IPv4 (`0.0.0.0`) ONLY when IPv6 is unavailable on
    /// the host — never silently hiding `EADDRINUSE` / `EACCES` errors that would break 6PN.
    private func createListeningSocket(port: UInt16, bindHost: String?) throws -> Int32 {
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif

        if let bindHost {
            var cleaned = bindHost
            if cleaned.hasPrefix("["), cleaned.hasSuffix("]") {
                cleaned = String(cleaned.dropFirst().dropLast())
            }
            var addr6Literal = in6_addr()
            if inet_pton(AF_INET6, cleaned, &addr6Literal) == 1 {
                let v6FD = socket(AF_INET6, streamType, 0)
                guard v6FD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var reuse: Int32 = 1
                setsockopt(v6FD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
                var v6Only: Int32 = 1
                setsockopt(v6FD, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

                var addr6 = sockaddr_in6()
                #if !os(Linux)
                addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                #endif
                addr6.sin6_family = sa_family_t(AF_INET6)
                addr6.sin6_port = port.bigEndian
                addr6.sin6_addr = addr6Literal

                let bindResult = withUnsafePointer(to: &addr6) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(v6FD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                guard bindResult == 0, listen(v6FD, 128) == 0 else {
                    let err = errno
                    close(v6FD)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                return v6FD
            }

            var addr4Literal = in_addr()
            if inet_pton(AF_INET, cleaned, &addr4Literal) == 1 {
                let v4FD = socket(AF_INET, streamType, 0)
                guard v4FD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var reuse: Int32 = 1
                setsockopt(v4FD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

                var addr4 = sockaddr_in()
                #if !os(Linux)
                addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                addr4.sin_family = sa_family_t(AF_INET)
                addr4.sin_port = port.bigEndian
                addr4.sin_addr = addr4Literal

                let bindResult = withUnsafePointer(to: &addr4) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(v4FD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindResult == 0, listen(v4FD, 128) == 0 else {
                    let err = errno
                    close(v4FD)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                return v4FD
            }

            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }

        let v6FD = socket(AF_INET6, streamType, 0)
        if v6FD >= 0 {
            var reuse: Int32 = 1
            setsockopt(v6FD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var v6Only: Int32 = 0
            setsockopt(v6FD, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

            var addr6 = sockaddr_in6()
            #if !os(Linux)
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            addr6.sin6_addr = in6addr_any

            let bindResult = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(v6FD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bindResult == 0 && listen(v6FD, 128) == 0 {
                return v6FD
            }
            let v6Err = errno
            close(v6FD)
            guard Self.isIPv6UnavailableError(v6Err) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(v6Err))
            }
        } else {
            let v6SockErr = errno
            guard Self.isIPv6UnavailableError(v6SockErr) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(v6SockErr))
            }
        }

        // IPv4 fallback (only when IPv6 is genuinely unsupported on this host).
        let v4FD = socket(AF_INET, streamType, 0)
        guard v4FD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var opt: Int32 = 1
        setsockopt(v4FD, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if !os(Linux)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(v4FD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(v4FD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        guard listen(v4FD, 128) == 0 else {
            let err = errno
            close(v4FD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return v4FD
    }

    /// Runs all blocking POSIX socket reads on the bounded read pool (never on Swift's
    /// cooperative thread pool), enforces total + idle/trickle read deadlines against Slowloris
    /// trickling, and dispatches response writes onto a dedicated `writeQueue` so slow
    /// readers cannot starve response completion.
    private static func configureNoSigPipe(fd: Int32) {
        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #else
        _ = fd
        #endif
    }

    internal static func processConnectionOnIOQueue(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        ioQueue: DispatchQueue,
        writeQueue: DispatchQueue? = nil,
        writeDispatcher: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
        limiter: ConnectionLimiter,
        alreadyBoundIP: Bool = true,
        readDeadlineSeconds: TimeInterval = POSIXHTTPServer.totalReadDeadlineSeconds,
        idleReadTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultIdleReadTimeoutSeconds,
        headerDeadlineSeconds: TimeInterval? = nil,
        initialHeaderBuffer: Data = Data(),
        canBlockForHeader: Bool = true,
        isStopping: (@Sendable () -> Bool)? = nil,
        onPreHeaderFinished: (@Sendable () -> Void)? = nil,
        onIncompleteHeader: (@Sendable (Data) -> Void)? = nil,
        onComplete: (@Sendable () -> Void)? = nil
    ) {
        _ = ioQueue
        Self.configureNoSigPipe(fd: fd)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0, (flags & O_NONBLOCK) == 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let enqueueWrite: @Sendable (@escaping @Sendable () -> Void) -> Void
        if let writeDispatcher {
            enqueueWrite = writeDispatcher
        } else {
            let targetWriteQueue = writeQueue ?? fallbackWriteQueue
            enqueueWrite = { work in targetWriteQueue.async(execute: work) }
        }

        let readResult = readHTTPRequest(
            fd: fd,
            peerIP: peerIP,
            router: router,
            limiter: limiter,
            alreadyBoundIP: alreadyBoundIP,
            deadlineSeconds: readDeadlineSeconds,
            idleTimeoutSeconds: min(readDeadlineSeconds, max(0.05, idleReadTimeoutSeconds)),
            headerDeadlineSeconds: headerDeadlineSeconds,
            initialHeaderBuffer: initialHeaderBuffer,
            canBlockForHeader: canBlockForHeader,
            isStopping: isStopping,
            onPreHeaderFinished: onPreHeaderFinished
        )
        switch readResult {
        case .incompleteHeader(let partialHeader):
            if let onIncompleteHeader {
                onIncompleteHeader(partialHeader)
            } else {
                close(fd)
                limiter.release(ip: alreadyBoundIP ? peerIP : nil)
            }
            onComplete?()
        case .perIPLimitExceeded:
            let response = HTTPResponse(statusCode: 429, json: ["error": "Too many concurrent connections."])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: nil)
                onComplete?()
            }
        case .payloadTooLarge(let boundIP):
            let response = HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: boundIP)
                onComplete?()
            }
        case .malformed(let boundIP):
            let response = HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: boundIP)
                onComplete?()
            }
        case .unsupportedHTTPVersion(let boundIP):
            let response = HTTPResponse(statusCode: 505, json: ["error": "HTTP version not supported"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: boundIP)
                onComplete?()
            }
        case .timedOut(let boundIP):
            close(fd)
            limiter.release(ip: boundIP)
            onComplete?()
        case .request(let req, let boundIP):
            Task {
                let response = await router.handle(req)
                enqueueWrite {
                    Self.writeResponseAndClose(fd: fd, response: response)
                    limiter.release(ip: boundIP)
                    onComplete?()
                }
            }
        }
    }

    private enum SocketReadResult {
        case request(HTTPRequest, boundIP: String?)
        case payloadTooLarge(boundIP: String?)
        case malformed(boundIP: String?)
        case unsupportedHTTPVersion(boundIP: String?)
        case timedOut(boundIP: String?)
        case perIPLimitExceeded
        case incompleteHeader(Data)
    }

    private static let headerTerminator = Data("\r\n\r\n".utf8)

    private static func readHTTPRequest(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        limiter: ConnectionLimiter,
        alreadyBoundIP: Bool,
        deadlineSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval,
        headerDeadlineSeconds: TimeInterval? = nil,
        initialHeaderBuffer: Data = Data(),
        canBlockForHeader: Bool = true,
        isStopping: (@Sendable () -> Bool)? = nil,
        onPreHeaderFinished: (@Sendable () -> Void)? = nil
    ) -> SocketReadResult {
        defer { onPreHeaderFinished?() }
        let startTime = Date()
        let totalDeadline = startTime.addingTimeInterval(deadlineSeconds)
        let effectiveHeaderTimeout = min(deadlineSeconds, max(0.05, headerDeadlineSeconds ?? idleTimeoutSeconds))
        let headerDeadline = startTime.addingTimeInterval(effectiveHeaderTimeout)
        let maxPollSliceMs: Double = isStopping != nil ? 100.0 : 5000.0
        var lastProgressAt = startTime
        var headerBuffer = initialHeaderBuffer
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var parsedHeader: PushGatewayRouter.ParsedHeaderBlock?
        var bodyBuffer = Data()
        var expectedContentLength = 0
        var bodyStartedAt: Date?
        var boundIP: String? = alreadyBoundIP ? peerIP : nil

        // Phase 1: Read and parse the HTTP header block (capped at `maxHeaderBytes` and `headerDeadline`).
        while parsedHeader == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                lastProgressAt = Date()
                headerBuffer.append(contentsOf: chunk[0..<n])

                if let headerRange = headerBuffer.range(of: headerTerminator) {
                    guard headerRange.upperBound <= maxHeaderBytes else {
                        return .payloadTooLarge(boundIP: boundIP)
                    }
                    guard let headerText = String(data: headerBuffer[..<headerRange.lowerBound], encoding: .utf8) else {
                        return .malformed(boundIP: boundIP)
                    }
                    let parsed: PushGatewayRouter.ParsedHeaderBlock
                    switch PushGatewayRouter.parseHeaderBlockResult(headerText) {
                    case .success(let header):
                        parsed = header
                    case .failure(.malformed):
                        return .malformed(boundIP: boundIP)
                    case .failure(.unsupportedHTTPVersion):
                        return .unsupportedHTTPVersion(boundIP: boundIP)
                    }
                    if !alreadyBoundIP {
                        let resolvedIP = router.resolvedClientIP(headers: parsed.headers, remoteAddress: peerIP)
                        guard limiter.tryBindIP(resolvedIP) else {
                            return .perIPLimitExceeded
                        }
                        boundIP = resolvedIP
                    }
                    let bodyLimit = Self.bodyLimit(path: parsed.path, headers: parsed.headers, router: router)
                    expectedContentLength = parsed.contentLength ?? 0
                    if expectedContentLength > bodyLimit {
                        return .payloadTooLarge(boundIP: boundIP)
                    }
                    parsedHeader = parsed
                    bodyStartedAt = lastProgressAt

                    // Transfer any already-buffered body bytes directly into `bodyBuffer`
                    // and drop `headerBuffer` immediately (eliminating extra multi-MiB copies).
                    if expectedContentLength > 0 {
                        let initialReserve = min(expectedContentLength, 64 * 1024)
                        bodyBuffer.reserveCapacity(initialReserve)
                        let available = headerBuffer.endIndex - headerRange.upperBound
                        if available > 0 {
                            let toCopy = min(available, expectedContentLength)
                            bodyBuffer.append(headerBuffer[headerRange.upperBound..<(headerRange.upperBound + toCopy)])
                        }
                    }
                    headerBuffer = Data()
                    break
                } else if headerBuffer.count > maxHeaderBytes {
                    return .payloadTooLarge(boundIP: boundIP)
                }
                if lastProgressAt >= headerDeadline || lastProgressAt >= totalDeadline {
                    return .timedOut(boundIP: boundIP)
                }
                continue
            } else if n == 0 {
                return .malformed(boundIP: boundIP)
            } else {
                let err = errno
                if err == EINTR { continue }
                guard err == EAGAIN || err == EWOULDBLOCK else {
                    return .malformed(boundIP: boundIP)
                }
            }

            let now = Date()
            let remainingTotal = totalDeadline.timeIntervalSince(now)
            let remainingHeader = headerDeadline.timeIntervalSince(now)
            let waitSec = min(remainingTotal, remainingHeader)
            if waitSec <= 0 {
                return .timedOut(boundIP: boundIP)
            }
            if isStopping?() == true {
                return .timedOut(boundIP: boundIP)
            }
            if !canBlockForHeader {
                return .incompleteHeader(headerBuffer)
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = max(1, Int32(min(waitSec * 1000.0, maxPollSliceMs)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                let err = errno
                if err == EINTR { continue }
                return .malformed(boundIP: boundIP)
            }
            if ready == 0 {
                if isStopping?() == true {
                    return .timedOut(boundIP: boundIP)
                }
                if Date() >= headerDeadline || Date() >= totalDeadline {
                    return .timedOut(boundIP: boundIP)
                }
                continue
            }
        }

        // Release blocking pre-header waiter slot as soon as Phase 1 finishes.
        onPreHeaderFinished?()

        guard let header = parsedHeader else {
            return .malformed(boundIP: boundIP)
        }

        // Phase 2: Stream remaining body bytes directly into `bodyBuffer` with idle + trickle timeouts.
        let effectiveGrace = min(trickleGraceSeconds, max(0.1, idleTimeoutSeconds * 0.5))
        while bodyBuffer.count < expectedContentLength {
            let now = Date()
            let remainingTotal = totalDeadline.timeIntervalSince(now)
            let remainingIdle = lastProgressAt.addingTimeInterval(idleTimeoutSeconds).timeIntervalSince(now)
            let waitSec = min(remainingTotal, remainingIdle)
            if waitSec <= 0 {
                return .timedOut(boundIP: boundIP)
            }
            if let started = bodyStartedAt {
                let bodyElapsed = now.timeIntervalSince(started)
                if bodyElapsed >= effectiveGrace {
                    let bytesPerSec = Double(bodyBuffer.count) / bodyElapsed
                    if bytesPerSec < minTrickleBodyBytesPerSecond {
                        return .timedOut(boundIP: boundIP)
                    }
                }
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = max(1, Int32(min(waitSec * 1000.0, maxPollSliceMs)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                let err = errno
                if err == EINTR { continue }
                break
            }
            if ready == 0 {
                if isStopping?() == true {
                    return .timedOut(boundIP: boundIP)
                }
                let afterPoll = Date()
                if afterPoll >= totalDeadline || afterPoll >= lastProgressAt.addingTimeInterval(idleTimeoutSeconds) {
                    return .timedOut(boundIP: boundIP)
                }
                continue
            }

            let toRead = min(chunk.count, expectedContentLength - bodyBuffer.count)
            let n = recv(fd, &chunk, toRead, 0)
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                break
            }
            if n == 0 { break }
            lastProgressAt = Date()
            bodyBuffer.append(contentsOf: chunk[0..<n])
        }

        guard bodyBuffer.count == expectedContentLength else {
            return .malformed(boundIP: boundIP)
        }

        let req = HTTPRequest(
            method: header.method,
            path: header.path,
            headers: header.headers,
            body: bodyBuffer,
            remoteAddress: peerIP,
            query: header.query
        )
        return .request(req, boundIP: boundIP)
    }

    internal static func formatWireResponse(_ response: HTTPResponse) -> Data {
        let header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
            + "Content-Type: application/json\r\n"
            + "Cache-Control: no-store\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "Content-Length: \(response.body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        return wire
    }

    private static func writeResponseAndClose(fd: Int32, response: HTTPResponse) {
        defer { close(fd) }
        let wire = formatWireResponse(response)
        sendAll(fd: fd, data: wire, deadlineSeconds: totalWriteDeadlineSeconds)
    }

    private static func sendAll(fd: Int32, data: Data, deadlineSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(deadlineSeconds)
        #if os(Linux)
        let sendFlags = Int32(MSG_NOSIGNAL)
        #else
        let sendFlags: Int32 = 0
        #endif
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                let written = send(fd, base.advanced(by: totalSent), data.count - totalSent, sendFlags)
                if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let timeoutMs = max(1, Int32(min(remaining * 1000.0, 5000.0)))
                        let ready = poll(&pfd, 1, timeoutMs)
                        if ready < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if ready == 0 { break }
                        continue
                    }
                    break
                }
                if written == 0 { break }
                totalSent += written
            }
        }
    }

    private static func bodyLimit(path: String, headers: [String: String], router: PushGatewayRouter) -> Int {
        if router.isAuthorizedInternalSyncHeader(path: path, headers: headers) {
            return maxInternalSyncBodyBytes
        }
        return maxPublicBodyBytes
    }

    internal static func bodyLimit(forHeaderText headerText: String, router: PushGatewayRouter) -> Int {
        guard let parsed = PushGatewayRouter.parseHeaderBlock(headerText) else {
            return maxPublicBodyBytes
        }
        return bodyLimit(path: parsed.path, headers: parsed.headers, router: router)
    }
}
