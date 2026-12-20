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
    private var healthIPBuckets: [String: TokenBucket] = [:]
    private var healthGlobalBucket: TokenBucket?
    private var cachedHealthCounts: (storeGen: UInt64, cachedAt: Date, registered: Int, owned: Int)?
    private let maxRequestsPerMinutePerPubkey: Int
    private let maxTestPushesPerMinutePerPubkey: Int
    private let preAuthPerIPCapacity: Double
    private let preAuthGlobalCapacity: Double
    private let healthPerIPCapacity: Double
    private let healthGlobalCapacity: Double
    private let maxRateBuckets: Int
    private static let healthCacheTTLSeconds: TimeInterval = 2.0
    private static let maxLegacySyncResponseBytes = 3_500_000
    private static let nip98ReplayTTLSeconds: TimeInterval = TimeInterval(NIP98Verifier.maxClockSkewSeconds * 2 + 60)
    private static let nip98PruneMinIntervalSeconds: TimeInterval = 30.0
    private static let maxSeenNIP98Events = 16_384
    public static let defaultMaxRateBuckets = 8_192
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
        ipBuckets: inout [String: TokenBucket],
        globalBucketStorage: inout TokenBucket?,
        now: Date
    ) -> Bool {
        let perIPRefillPerSec = perIPCapacity / 60.0
        let globalRefillPerSec = globalCapacity / 60.0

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
        let isNew: Bool
        let storedDevice: DeviceRegistration
        switch store.registerChecked(pubkeyHex: authPubkey, device: device, now: now) {
        case .capacityReached:
            return HTTPResponse(statusCode: 503, json: ["error": "Gateway registration capacity reached."])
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

    /// Validates raw HTTP/1.1 headers against request-smuggling and header-ambiguity vectors:
    /// - Rejects any `Transfer-Encoding` header (chunked smuggling / TE.CL desync).
    /// - Rejects duplicate `Host`, `Authorization`, or `X-Cluster-Auth` headers.
    public static func validateRawHeaderText(_ headerText: String) -> Bool {
        parseHeaderBlock(headerText) != nil
    }

    /// Parses and validates an HTTP/1.1 header block in a single pass (used by both
    /// `POSIXHTTPServer.readHTTPRequest` and `parseHTTPRequest`).
    internal static func parseHeaderBlock(_ headerText: String) -> ParsedHeaderBlock? {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let fullTarget = String(parts[1])
        let targetPieces = fullTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = targetPieces.first.map(String.init) ?? fullTarget
        let query: String? = targetPieces.count > 1 ? String(targetPieces[1]) : nil

        var headers: [String: String] = [:]
        var hostCount = 0
        var authCount = 0
        var clusterAuthCount = 0
        var parsedContentLength: Int?

        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "transfer-encoding":
                return nil
            case "host":
                hostCount += 1
                if hostCount > 1 { return nil }
            case "authorization":
                authCount += 1
                if authCount > 1 { return nil }
            case ClusterAuth.headerName:
                clusterAuthCount += 1
                if clusterAuthCount > 1 { return nil }
            case "content-length":
                guard !value.isEmpty,
                      value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let val = Int(value),
                      val >= 0 else {
                    return nil
                }
                if let existing = parsedContentLength, existing != val {
                    return nil
                }
                parsedContentLength = val
            default:
                break
            }
            headers[name] = value
        }

        return ParsedHeaderBlock(
            method: method,
            path: path,
            query: query,
            headers: headers,
            contentLength: parsedContentLength
        )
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

    private struct QueuedReadConnection: Sendable {
        let fd: Int32
        let peerIP: String
        let alreadyBoundIP: Bool
        let acceptedAt: Date
    }

    /// Bounded reader pool that caps concurrent blocking `poll()` threads safely below
    /// Linux's 64-thread GCD limit and prioritizes queued sockets that already have
    /// `POLLIN` bytes ready so idle Slowloris sockets cannot head-of-line block fast clients.
    private final class BoundedSocketReadPool: @unchecked Sendable {
        private let lock = NSLock()
        private let queue: DispatchQueue
        let maxConcurrency: Int
        let readDeadlineSeconds: TimeInterval
        let idleReadTimeoutSeconds: TimeInterval
        private var activeWorkers = 0
        private var pending: [QueuedReadConnection] = []
        private var pollScratch: [pollfd] = []
        private var isDrainingForStop = false

        init(
            queue: DispatchQueue,
            maxConcurrency: Int,
            readDeadlineSeconds: TimeInterval,
            idleReadTimeoutSeconds: TimeInterval
        ) {
            self.queue = queue
            self.maxConcurrency = max(1, maxConcurrency)
            self.readDeadlineSeconds = max(0.05, readDeadlineSeconds)
            self.idleReadTimeoutSeconds = max(0.05, idleReadTimeoutSeconds)
        }

        func resetForStart() {
            lock.withLock {
                isDrainingForStop = false
            }
        }

        func drainAndCancelAll(limiter: ConnectionLimiter) {
            let dropped: [QueuedReadConnection] = lock.withLock {
                isDrainingForStop = true
                let all = pending
                pending.removeAll()
                return all
            }
            for item in dropped {
                close(item.fd)
                limiter.release(ip: item.alreadyBoundIP ? item.peerIP : nil)
            }
        }

        func enqueue(
            _ conn: QueuedReadConnection,
            router: PushGatewayRouter,
            limiter: ConnectionLimiter,
            writeDispatcher: BoundedWorkDispatcher,
            noteAnswer: @escaping @Sendable (Int) -> Void
        ) {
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
                limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                return
            }
            if action.spawn {
                spawnWorker(router: router, limiter: limiter, writeDispatcher: writeDispatcher, noteAnswer: noteAnswer)
            }
        }

        private func popNextReadyLocked() -> QueuedReadConnection? {
            guard !pending.isEmpty else { return nil }
            if pending.count > 1 {
                pollScratch.removeAll(keepingCapacity: true)
                pollScratch.reserveCapacity(pending.count)
                for conn in pending {
                    pollScratch.append(pollfd(fd: conn.fd, events: Int16(POLLIN), revents: 0))
                }
                let readyCount = pollScratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return 0 }
                    return poll(base, nfds_t(buf.count), 0)
                }
                if readyCount > 0 {
                    for idx in pollScratch.indices where pollScratch[idx].revents != 0 {
                        return pending.remove(at: idx)
                    }
                }
            }
            return pending.removeFirst()
        }

        private func spawnWorker(
            router: PushGatewayRouter,
            limiter: ConnectionLimiter,
            writeDispatcher: BoundedWorkDispatcher,
            noteAnswer: @escaping @Sendable (Int) -> Void
        ) {
            queue.async { [self] in
                while true {
                    let nextConn: QueuedReadConnection? = self.lock.withLock {
                        guard let item = self.popNextReadyLocked() else {
                            self.activeWorkers -= 1
                            return nil
                        }
                        return item
                    }
                    guard let nextConn else { return }
                    let elapsed = Date().timeIntervalSince(nextConn.acceptedAt)
                    if elapsed >= self.readDeadlineSeconds {
                        // Drop queued sockets that already exceeded the total read deadline
                        // unless readable bytes are immediately buffered in the kernel.
                        var pfd = pollfd(fd: nextConn.fd, events: Int16(POLLIN), revents: 0)
                        if poll(&pfd, 1, 0) <= 0 {
                            close(nextConn.fd)
                            limiter.release(ip: nextConn.alreadyBoundIP ? nextConn.peerIP : nil)
                            continue
                        }
                    }
                    let remaining = max(0.25, self.readDeadlineSeconds - elapsed)
                    POSIXHTTPServer.processConnectionOnIOQueue(
                        fd: nextConn.fd,
                        peerIP: nextConn.peerIP,
                        router: router,
                        ioQueue: self.queue,
                        writeQueue: nil,
                        writeDispatcher: { work in writeDispatcher.submit(work) },
                        limiter: limiter,
                        alreadyBoundIP: nextConn.alreadyBoundIP,
                        readDeadlineSeconds: remaining,
                        idleReadTimeoutSeconds: min(remaining, self.idleReadTimeoutSeconds),
                        noteAnswer: noteAnswer
                    )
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
    /// Counts one answer by its status and logs the summary line when one is due.
    /// It is internal, so a test can drive the write path with it.
    let noteAnswer: @Sendable (Int) -> Void

    private static let maxPublicBodyBytes = 64 * 1024
    private static let maxInternalSyncBodyBytes = 4 * 1024 * 1024
    private static let maxHeaderBytes = 16 * 1024
    public static let defaultMaxConcurrentConnections = 256
    public static let defaultMaxConnectionsPerIP = 16
    /// Capped at half of Linux's 64-thread `swift-corelibs-libdispatch` pool so blocking
    /// `poll()` reads can never starve `writeQueue` or Swift Concurrency tasks.
    public static let defaultMaxConcurrentReads = 32
    public static let defaultMaxConcurrentWrites = 16
    public static let defaultReadDeadlineSeconds: TimeInterval = 5.0
    public static let defaultIdleReadTimeoutSeconds: TimeInterval = 2.0
    private static let minTrickleBodyBytesPerSecond: Double = 512.0
    private static let trickleGraceSeconds: TimeInterval = 1.0
    private static let totalReadDeadlineSeconds: TimeInterval = defaultReadDeadlineSeconds
    private static let totalWriteDeadlineSeconds: TimeInterval = 5.0

    public init(
        port: UInt16,
        router: PushGatewayRouter,
        bindHost: String? = nil,
        maxConcurrentConnections: Int = POSIXHTTPServer.defaultMaxConcurrentConnections,
        maxConnectionsPerIP: Int = POSIXHTTPServer.defaultMaxConnectionsPerIP,
        maxConcurrentReads: Int = POSIXHTTPServer.defaultMaxConcurrentReads,
        maxConcurrentWrites: Int = POSIXHTTPServer.defaultMaxConcurrentWrites,
        readDeadlineSeconds: TimeInterval = POSIXHTTPServer.defaultReadDeadlineSeconds,
        idleReadTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultIdleReadTimeoutSeconds,
        logLine: @escaping @Sendable (String) -> Void = { print($0) }
    ) {
        self.port = port
        self.bindHost = bindHost?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? bindHost?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        self.router = router
        self.connectionLimiter = ConnectionLimiter(
            maxTotal: maxConcurrentConnections,
            maxPerIP: maxConnectionsPerIP
        )
        self.readPool = BoundedSocketReadPool(
            queue: ioQueue,
            maxConcurrency: min(max(1, maxConcurrentReads), 48),
            readDeadlineSeconds: readDeadlineSeconds,
            idleReadTimeoutSeconds: idleReadTimeoutSeconds
        )
        self.writeDispatcher = BoundedWorkDispatcher(
            queue: writeQueue,
            maxConcurrency: min(max(1, maxConcurrentWrites), 16)
        )
        let rejectionTally = RejectionTally()
        self.noteAnswer = { status in
            if let line = rejectionTally.record(status: status, now: Date()) {
                logLine(line)
            }
        }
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
        readPool.drainAndCancelAll(limiter: connectionLimiter)
        if fdToClose >= 0 {
            _ = shutdown(fdToClose, Int32(SHUT_RDWR))
            close(fdToClose)
        }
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
            let alreadyBoundIP: Bool
            if trustProxy {
                // Behind Fly.io's edge proxy all public sockets share `fly-proxy`'s peer IP:
                // enforce the global socket ceiling now and bind per-client-IP concurrency
                // once the HTTP header block (`Fly-Client-IP`) has been read.
                guard connectionLimiter.tryAcquireGlobal() else {
                    close(clientFD)
                    continue
                }
                alreadyBoundIP = false
            } else {
                guard connectionLimiter.tryAcquire(ip: peerIP) else {
                    // Shed excess global or per-IP connections immediately (Slowloris mitigation).
                    close(clientFD)
                    continue
                }
                alreadyBoundIP = true
            }

            Self.configureNoSigPipe(fd: clientFD)
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            }

            readPool.enqueue(
                QueuedReadConnection(
                    fd: clientFD,
                    peerIP: peerIP,
                    alreadyBoundIP: alreadyBoundIP,
                    acceptedAt: Date()
                ),
                router: router,
                limiter: connectionLimiter,
                writeDispatcher: writeDispatcher,
                noteAnswer: noteAnswer
            )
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
        noteAnswer: @escaping @Sendable (Int) -> Void = { _ in }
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
            idleTimeoutSeconds: min(readDeadlineSeconds, max(0.05, idleReadTimeoutSeconds))
        )
        switch readResult {
        case .perIPLimitExceeded:
            let response = HTTPResponse(statusCode: 429, json: ["error": "Too many concurrent connections."])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response, noteAnswer: noteAnswer)
                limiter.release(ip: nil)
            }
        case .payloadTooLarge(let boundIP):
            let response = HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response, noteAnswer: noteAnswer)
                limiter.release(ip: boundIP)
            }
        case .malformed(let boundIP):
            let response = HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response, noteAnswer: noteAnswer)
                limiter.release(ip: boundIP)
            }
        case .timedOut(let boundIP):
            close(fd)
            limiter.release(ip: boundIP)
        case .request(let req, let boundIP):
            Task {
                let response = await router.handle(req)
                enqueueWrite {
                    Self.writeResponseAndClose(fd: fd, response: response, noteAnswer: noteAnswer)
                    limiter.release(ip: boundIP)
                }
            }
        }
    }

    private enum SocketReadResult {
        case request(HTTPRequest, boundIP: String?)
        case payloadTooLarge(boundIP: String?)
        case malformed(boundIP: String?)
        case timedOut(boundIP: String?)
        case perIPLimitExceeded
    }

    private static let headerTerminator = Data("\r\n\r\n".utf8)

    private static func readHTTPRequest(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        limiter: ConnectionLimiter,
        alreadyBoundIP: Bool,
        deadlineSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval
    ) -> SocketReadResult {
        let startTime = Date()
        let totalDeadline = startTime.addingTimeInterval(deadlineSeconds)
        let headerDeadline = startTime.addingTimeInterval(min(deadlineSeconds, idleTimeoutSeconds))
        var lastProgressAt = startTime
        var headerBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var parsedHeader: PushGatewayRouter.ParsedHeaderBlock?
        var bodyBuffer = Data()
        var expectedContentLength = 0
        var bodyStartedAt: Date?
        var boundIP: String? = alreadyBoundIP ? peerIP : nil

        // Phase 1: Read and parse the HTTP header block (capped at `maxHeaderBytes` and `headerDeadline`).
        while parsedHeader == nil {
            let now = Date()
            let remainingTotal = totalDeadline.timeIntervalSince(now)
            let remainingHeader = headerDeadline.timeIntervalSince(now)
            let waitSec = min(remainingTotal, remainingHeader)
            if waitSec <= 0 {
                return .timedOut(boundIP: boundIP)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = max(1, Int32(min(waitSec * 1000.0, 5000.0)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                let err = errno
                if err == EINTR { continue }
                return .malformed(boundIP: boundIP)
            }
            if ready == 0 {
                return .timedOut(boundIP: boundIP)
            }

            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                return .malformed(boundIP: boundIP)
            }
            if n == 0 {
                return .malformed(boundIP: boundIP)
            }
            lastProgressAt = Date()
            headerBuffer.append(contentsOf: chunk[0..<n])

            if let headerRange = headerBuffer.range(of: headerTerminator) {
                guard headerRange.upperBound <= maxHeaderBytes else {
                    return .payloadTooLarge(boundIP: boundIP)
                }
                guard let headerText = String(data: headerBuffer[..<headerRange.lowerBound], encoding: .utf8),
                      let parsed = PushGatewayRouter.parseHeaderBlock(headerText) else {
                    return .malformed(boundIP: boundIP)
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
                    let available = headerBuffer.count - headerRange.upperBound
                    if available > 0 {
                        let toCopy = min(available, expectedContentLength)
                        bodyBuffer.append(headerBuffer[headerRange.upperBound..<(headerRange.upperBound + toCopy)])
                    }
                }
                headerBuffer = Data()
            } else if headerBuffer.count > maxHeaderBytes {
                return .payloadTooLarge(boundIP: boundIP)
            }
        }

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
            let timeoutMs = max(1, Int32(min(waitSec * 1000.0, 5000.0)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                let err = errno
                if err == EINTR { continue }
                break
            }
            if ready == 0 {
                return .timedOut(boundIP: boundIP)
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

    private static func writeResponseAndClose(fd: Int32, response: HTTPResponse, noteAnswer: @Sendable (Int) -> Void) {
        defer { close(fd) }
        // Every answer of this server goes through this write, so one call here
        // counts all rejections. The closure gets only the status code.
        noteAnswer(response.statusCode)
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
