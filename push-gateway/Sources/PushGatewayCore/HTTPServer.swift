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

public struct HTTPRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
    public let remoteAddress: String?

    public init(
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        remoteAddress: String? = nil
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.remoteAddress = remoteAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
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

    private let store: RegistrationStore
    private let apns: APNSClient
    private let allowedOrigins: Set<String>
    private let allowedBundleIDs: Set<String>
    private let clusterAuthToken: String?
    private let region: String?
    private let routeScope: RouteScope
    private let onSubscriptionsChanged: @Sendable () -> Void
    private let relayCountProvider: @Sendable () -> Int
    private let clusterPeerCountProvider: @Sendable () -> Int
    private let ownedPubkeyCountProvider: (@Sendable () -> Int)?
    private let onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)?
    private let onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)?

    private let guardLock = NSLock()
    private var seenNIP98EventIDs: [String: Date] = [:]
    private var rateBuckets: [String: [Date]] = [:]
    private var preAuthIPBuckets: [String: TokenBucket] = [:]
    private var preAuthGlobalBucket: TokenBucket?
    private let maxRequestsPerMinutePerPubkey: Int
    private let maxTestPushesPerMinutePerPubkey: Int
    private let preAuthPerIPCapacity: Double
    private let preAuthGlobalCapacity: Double
    private static let nip98ReplayTTLSeconds: TimeInterval = TimeInterval(NIP98Verifier.maxClockSkewSeconds * 2 + 60)
    private static let maxSeenNIP98Events = 16_384
    private static let maxRateBuckets = 8_192
    private static let maxPreAuthIPBuckets = 16_384

    public init(
        store: RegistrationStore,
        apns: APNSClient,
        allowedOrigins: Set<String> = [],
        allowedBundleIDs: Set<String>? = nil,
        relayCountProvider: @escaping @Sendable () -> Int = { 0 },
        onSubscriptionsChanged: @escaping @Sendable () -> Void = {},
        clusterAuthToken: String? = nil,
        clusterPeerCountProvider: @escaping @Sendable () -> Int = { 1 },
        ownedPubkeyCountProvider: (@Sendable () -> Int)? = nil,
        region: String? = nil,
        routeScope: RouteScope = .all,
        maxRequestsPerMinutePerPubkey: Int = 30,
        maxTestPushesPerMinutePerPubkey: Int = 5,
        preAuthPerIPRatePerMinute: Int = 60,
        preAuthGlobalRatePerMinute: Int = 1_200,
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
        self.relayCountProvider = relayCountProvider
        self.onSubscriptionsChanged = onSubscriptionsChanged
        self.clusterPeerCountProvider = clusterPeerCountProvider
        self.ownedPubkeyCountProvider = ownedPubkeyCountProvider
        self.maxRequestsPerMinutePerPubkey = max(1, maxRequestsPerMinutePerPubkey)
        self.maxTestPushesPerMinutePerPubkey = max(1, maxTestPushesPerMinutePerPubkey)
        self.preAuthPerIPCapacity = Double(max(1, preAuthPerIPRatePerMinute))
        self.preAuthGlobalCapacity = Double(max(1, preAuthGlobalRatePerMinute))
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

    private static func resolvedClientIP(for request: HTTPRequest) -> String {
        if let flyIP = request.header("fly-client-ip")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !flyIP.isEmpty {
            return normalizeClientIP(flyIP)
        }
        return normalizeClientIP(request.remoteAddress)
    }

    /// Enforces pre-auth per-IP and global token-bucket rate limits BEFORE any NIP-98
    /// Base64/JSON/SHA-256/Schnorr verification so attackers cannot burn CPU or Sybil-fill `maxPubkeys`.
    private func allowPreAuthRequest(_ request: HTTPRequest, now: Date) -> Bool {
        let clientIP = Self.resolvedClientIP(for: request)
        let perIPRefillPerSec = preAuthPerIPCapacity / 60.0
        let globalRefillPerSec = preAuthGlobalCapacity / 60.0

        return guardLock.withLock {
            var ipBucket = preAuthIPBuckets[clientIP] ?? TokenBucket(tokens: preAuthPerIPCapacity, lastRefill: now)
            let ipElapsed = max(0, now.timeIntervalSince(ipBucket.lastRefill))
            ipBucket.tokens = min(preAuthPerIPCapacity, ipBucket.tokens + ipElapsed * perIPRefillPerSec)
            ipBucket.lastRefill = now

            // Check per-IP bucket BEFORE global so one abusive IP cannot drain the global bucket.
            guard ipBucket.tokens >= 1.0 else {
                preAuthIPBuckets[clientIP] = ipBucket
                return false
            }

            var globalBucket = preAuthGlobalBucket ?? TokenBucket(tokens: preAuthGlobalCapacity, lastRefill: now)
            let globalElapsed = max(0, now.timeIntervalSince(globalBucket.lastRefill))
            globalBucket.tokens = min(preAuthGlobalCapacity, globalBucket.tokens + globalElapsed * globalRefillPerSec)
            globalBucket.lastRefill = now

            guard globalBucket.tokens >= 1.0 else {
                preAuthGlobalBucket = globalBucket
                return false
            }

            ipBucket.tokens -= 1.0
            globalBucket.tokens -= 1.0
            preAuthGlobalBucket = globalBucket

            if preAuthIPBuckets[clientIP] == nil && preAuthIPBuckets.count >= Self.maxPreAuthIPBuckets {
                let staleCutoff = now.addingTimeInterval(-120)
                preAuthIPBuckets = preAuthIPBuckets.filter { $0.value.lastRefill > staleCutoff }
                if preAuthIPBuckets.count >= Self.maxPreAuthIPBuckets {
                    let evictCount = max(1, preAuthIPBuckets.count / 4)
                    let oldest = preAuthIPBuckets
                        .sorted { $0.value.lastRefill < $1.value.lastRefill }
                        .prefix(evictCount)
                    for (key, _) in oldest {
                        preAuthIPBuckets.removeValue(forKey: key)
                    }
                }
            }
            preAuthIPBuckets[clientIP] = ipBucket
            return true
        }
    }

    private func recordNIP98EventIfFresh(_ eventID: String, now: Date) -> Bool {
        guardLock.withLock {
            let cutoff = now.addingTimeInterval(-Self.nip98ReplayTTLSeconds)
            if seenNIP98EventIDs.count > Self.maxSeenNIP98Events / 2 {
                seenNIP98EventIDs = seenNIP98EventIDs.filter { $0.value >= cutoff }
            }
            if let seenAt = seenNIP98EventIDs[eventID], seenAt >= cutoff {
                return false
            }
            if seenNIP98EventIDs.count >= Self.maxSeenNIP98Events {
                let oldest = seenNIP98EventIDs.sorted { $0.value < $1.value }.prefix(Self.maxSeenNIP98Events / 4)
                for (id, _) in oldest { seenNIP98EventIDs.removeValue(forKey: id) }
            }
            seenNIP98EventIDs[eventID] = now
            return true
        }
    }

    private func allowRateLimited(bucketKey: String, limitPerMinute: Int, now: Date) -> Bool {
        guardLock.withLock {
            let cutoff = now.addingTimeInterval(-60)
            var timestamps = (rateBuckets[bucketKey] ?? []).filter { $0 > cutoff }
            guard timestamps.count < limitPerMinute else {
                rateBuckets[bucketKey] = timestamps
                return false
            }
            timestamps.append(now)
            if rateBuckets[bucketKey] == nil && rateBuckets.count >= Self.maxRateBuckets {
                rateBuckets = rateBuckets.filter { ($0.value.last ?? .distantPast) > cutoff }
                if rateBuckets.count >= Self.maxRateBuckets {
                    // Evict only the oldest 25% of buckets so ephemeral-key flooding
                    // cannot reset active rate limits for targeted pubkeys.
                    let evictCount = max(1, rateBuckets.count / 4)
                    let oldest = rateBuckets
                        .sorted { ($0.value.last ?? .distantPast) < ($1.value.last ?? .distantPast) }
                        .prefix(evictCount)
                    for (key, _) in oldest {
                        rateBuckets.removeValue(forKey: key)
                    }
                }
            }
            rateBuckets[bucketKey] = timestamps
            return true
        }
    }

    private static func isValidDeviceToken(_ token: String) -> Bool {
        guard token.utf8.count >= 16, token.utf8.count <= 256 else { return false }
        return token.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    private static func isValidInternalDeviceToken(_ token: String) -> Bool {
        guard token.utf8.count >= 64, token.utf8.count <= 256 else { return false }
        return token.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    private static func isValidPubkeyHex(_ pubkey: String) -> Bool {
        guard pubkey.utf8.count == 64 else { return false }
        return pubkey.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    public func handle(_ request: HTTPRequest, now: Date = Date()) async -> HTTPResponse {
        if request.header("transfer-encoding") != nil {
            return HTTPResponse(statusCode: 400, json: ["error": "Transfer-Encoding is not supported."])
        }

        switch (request.method.uppercased(), request.path) {
        case ("GET", "/health"):
            let registered = store.pubkeyCount
            let owned = ownedPubkeyCountProvider?() ?? registered
            var health: [String: Any] = [
                "ok": true,
                "registered_pubkeys": registered,
                "owned_pubkeys": owned,
                "cluster_peers": clusterPeerCountProvider(),
                "relays": relayCountProvider()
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
            platform: payload.device.platform,
            bundleID: resolvedBundleID,
            sandbox: payload.device.sandbox,
            silentOnly: payload.device.silentOnly,
            updatedAt: payload.device.updatedAt
        )
        if store.applyRemoteRegister(pubkeyHex: cleanPubkey, device: sanitizedDevice, now: now) {
            onSubscriptionsChanged()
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
        if !request.body.isEmpty {
            guard let remote = try? JSONDecoder().decode(RegistrationSnapshot.self, from: request.body) else {
                return HTTPResponse(statusCode: 400, json: ["error": "Invalid snapshot payload."])
            }
            if store.merge(snapshot: remote, now: now) {
                onSubscriptionsChanged()
            }
        }
        let merged = store.snapshot(now: now)
        let encoded = (try? JSONEncoder().encode(merged)) ?? Data("{}".utf8)
        return HTTPResponse(statusCode: 200, body: encoded)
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
            platform: payload.platform ?? "ios",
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
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return false }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return false }

        var hostCount = 0
        var authCount = 0
        var clusterAuthCount = 0
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else { return false }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            switch name {
            case "transfer-encoding":
                return false
            case "host":
                hostCount += 1
                if hostCount > 1 { return false }
            case "authorization":
                authCount += 1
                if authCount > 1 { return false }
            case ClusterAuth.headerName:
                clusterAuthCount += 1
                if clusterAuthCount > 1 { return false }
            default:
                break
            }
        }
        return true
    }

    /// Parses a raw HTTP/1.1 request buffer.
    public static func parseHTTPRequest(_ raw: Data, remoteAddress: String? = nil) -> HTTPRequest? {
        guard let headerRange = raw.range(of: Data("\r\n\r\n".utf8)),
              let headerString = String(data: raw[..<headerRange.lowerBound], encoding: .utf8) else {
            return nil
        }
        guard validateRawHeaderText(headerString) else {
            return nil
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let fullTarget = String(parts[1])
        let path = fullTarget.split(separator: "?").first.map(String.init) ?? fullTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }

        let body = Data(raw[headerRange.upperBound...])
        return HTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
            remoteAddress: remoteAddress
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

        func release(ip: String) {
            lock.withLock {
                if totalActive > 0 {
                    totalActive -= 1
                }
                if let count = activeByIP[ip] {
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

    private let port: UInt16
    private let bindHost: String?
    private let router: PushGatewayRouter
    private let stateLock = NSLock()
    private var serverFD: Int32 = -1
    private var actualBoundPort: UInt16 = 0
    private var isStopped = false
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-io", attributes: .concurrent)
    private let acceptQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-accept")
    private let connectionLimiter: ConnectionLimiter

    private static let maxPublicBodyBytes = 64 * 1024
    private static let maxInternalSyncBodyBytes = 4 * 1024 * 1024
    private static let maxHeaderBytes = 16 * 1024
    public static let defaultMaxConcurrentConnections = 256
    public static let defaultMaxConnectionsPerIP = 16
    private static let totalReadDeadlineSeconds: TimeInterval = 5.0
    private static let totalWriteDeadlineSeconds: TimeInterval = 5.0

    public init(
        port: UInt16,
        router: PushGatewayRouter,
        bindHost: String? = nil,
        maxConcurrentConnections: Int = POSIXHTTPServer.defaultMaxConcurrentConnections,
        maxConnectionsPerIP: Int = POSIXHTTPServer.defaultMaxConnectionsPerIP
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
    }

    private func startListening() throws -> Int32 {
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
        while true {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if stateLock.withLock({ isStopped }) {
                    return
                }
                if errno == EBADF || errno == EINVAL {
                    return
                }
                continue
            }
            let peerIP = Self.extractPeerIP(from: &clientAddr) ?? "unknown"
            guard connectionLimiter.tryAcquire(ip: peerIP) else {
                // Shed excess global or per-IP connections immediately (Slowloris mitigation).
                close(clientFD)
                continue
            }
            let router = self.router
            let limiter = self.connectionLimiter
            let ioQueue = self.ioQueue
            ioQueue.async {
                Self.processConnectionOnIOQueue(
                    fd: clientFD,
                    peerIP: peerIP,
                    router: router,
                    ioQueue: ioQueue,
                    limiter: limiter
                )
            }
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

    /// Creates a listening socket. When `bindHost` is `nil`, binds dual-stack IPv6 (`::` with
    /// `IPV6_V6ONLY = 0`) with IPv4 (`0.0.0.0`) fallback so both Fly.io 6PN IPv6 peers and
    /// IPv4 edge-proxy traffic are accepted. When `bindHost` is set, binds only to that IP.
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
            close(v6FD)
        }

        // IPv4 fallback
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
            close(v4FD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard listen(v4FD, 128) == 0 else {
            close(v4FD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return v4FD
    }

    /// Runs all blocking POSIX socket reads on the dedicated I/O queue (never on Swift's
    /// cooperative thread pool), enforces a total wall-clock read deadline against Slowloris
    /// trickling, and only dispatches parsed requests into async Swift concurrency.
    internal static func processConnectionOnIOQueue(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        ioQueue: DispatchQueue,
        limiter: ConnectionLimiter
    ) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let readResult = readHTTPRequest(
            fd: fd,
            peerIP: peerIP,
            router: router,
            deadlineSeconds: totalReadDeadlineSeconds
        )
        switch readResult {
        case .payloadTooLarge:
            let response = HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
            writeResponseAndClose(fd: fd, response: response)
            limiter.release(ip: peerIP)
        case .malformed:
            let response = HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
            writeResponseAndClose(fd: fd, response: response)
            limiter.release(ip: peerIP)
        case .timedOut:
            close(fd)
            limiter.release(ip: peerIP)
        case .request(let req):
            Task {
                let response = await router.handle(req)
                ioQueue.async {
                    Self.writeResponseAndClose(fd: fd, response: response)
                    limiter.release(ip: peerIP)
                }
            }
        }
    }

    private enum SocketReadResult {
        case request(HTTPRequest)
        case payloadTooLarge
        case malformed
        case timedOut
    }

    private static func readHTTPRequest(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        deadlineSeconds: TimeInterval
    ) -> SocketReadResult {
        let deadline = Date().addingTimeInterval(deadlineSeconds)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var headerEndOffset: Int?
        var expectedContentLength = 0
        var maxTotalBytes = maxHeaderBytes + maxPublicBodyBytes

        while buffer.count < maxTotalBytes {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                return .timedOut
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = max(1, Int32(min(remaining * 1000.0, 5000.0)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                return .timedOut
            }

            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            if n == 0 { break }
            buffer.append(contentsOf: chunk[0..<n])

            if headerEndOffset == nil, let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard headerRange.upperBound <= maxHeaderBytes else {
                    return .payloadTooLarge
                }
                headerEndOffset = headerRange.upperBound
                guard let headerText = String(data: buffer[..<headerRange.lowerBound], encoding: .utf8),
                      PushGatewayRouter.validateRawHeaderText(headerText) else {
                    return .malformed
                }
                let bodyLimit = Self.bodyLimit(forHeaderText: headerText, router: router)
                maxTotalBytes = headerRange.upperBound + bodyLimit
                switch Self.parseContentLength(from: headerText) {
                case .none:
                    expectedContentLength = 0
                case .valid(let length):
                    expectedContentLength = length
                case .invalid:
                    return .malformed
                }
                if expectedContentLength > bodyLimit {
                    return .payloadTooLarge
                }
            } else if headerEndOffset == nil && buffer.count > maxHeaderBytes {
                return .payloadTooLarge
            }

            if let endOffset = headerEndOffset {
                let bodySoFar = buffer.count - endOffset
                if bodySoFar >= expectedContentLength { break }
            }
        }

        guard let endOffset = headerEndOffset else {
            return .malformed
        }
        let bodySoFar = buffer.count - endOffset
        guard bodySoFar >= expectedContentLength else {
            return .malformed
        }
        if expectedContentLength > (maxTotalBytes - endOffset) {
            return .payloadTooLarge
        }
        let exactRequestData = Data(buffer[..<(endOffset + expectedContentLength)])
        guard let req = PushGatewayRouter.parseHTTPRequest(exactRequestData, remoteAddress: peerIP) else {
            return .malformed
        }
        return .request(req)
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
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                let written = send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let timeoutMs = max(1, Int32(min(remaining * 1000.0, 5000.0)))
                        if poll(&pfd, 1, timeoutMs) <= 0 { break }
                        continue
                    }
                    break
                }
                if written == 0 { break }
                totalSent += written
            }
        }
    }

    internal static func bodyLimit(forHeaderText headerText: String, router: PushGatewayRouter) -> Int {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return maxPublicBodyBytes }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return maxPublicBodyBytes }
        let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        if router.isAuthorizedInternalSyncHeader(path: path, headers: headers) {
            return maxInternalSyncBodyBytes
        }
        return maxPublicBodyBytes
    }

    private enum ContentLengthResult {
        case none
        case valid(Int)
        case invalid
    }

    private static func parseContentLength(from headerText: String) -> ContentLengthResult {
        var parsed: Int?
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "content-length" else { continue }
            let rawValue = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !rawValue.isEmpty,
                  rawValue.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let val = Int(rawValue),
                  val >= 0 else {
                return .invalid
            }
            if let existing = parsed, existing != val {
                return .invalid
            }
            parsed = val
        }
        if let parsed {
            return .valid(parsed)
        }
        return .none
    }
}
