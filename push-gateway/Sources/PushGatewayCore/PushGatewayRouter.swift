//
// PushGatewayRouter.swift
// PushGatewayCore
//
// HTTP endpoint routing, NIP-98 authentication, and cluster sync dispatch for
// the BitChat Push Gateway.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

public final class PushGatewayRouter: @unchecked Sendable {
    public enum RouteScope: Equatable, Sendable {
        case all
        case publicOnly
        case internalOnly
    }

    internal struct TokenBucket {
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

    internal struct RateBucket {
        var timestamps: [Date]
        var limitPerMinute: Int
        var lastSeen: Date

        var isSaturated: Bool {
            timestamps.count >= limitPerMinute
        }
    }

    internal let store: RegistrationStore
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
    internal let ownedPubkeyCountProvider: (@Sendable () -> Int)?
    internal let pubkeyCountsProvider: (@Sendable () -> (registered: Int, owned: Int))?
    private let onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)?
    private let onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)?
    private let verifyDeviceTokenWithAPNs: Bool
    /// Runs for each unregister that is let past the limits, right after that is decided.
    /// Only tests set it, before the first request, to hold such a request while others arrive.
    internal var unmeteredUnregisterForTesting: (@Sendable () -> Void)?

    internal let guardLock = NSLock()
    internal var seenNIP98EventIDs: [String: Date] = [:]
    internal var lastNIP98PruneAt: Date?
    internal var rateBuckets: [String: RateBucket] = [:]
    internal var preAuthIPBuckets: [String: TokenBucket] = [:]
    internal var signedGlobalBucket: TokenBucket?
    internal var newPubkeyIPBuckets: [String: TokenBucket] = [:]
    internal var newPubkeyGlobalBucket: TokenBucket?
    internal var healthIPBuckets: [String: TokenBucket] = [:]
    internal var healthGlobalBucket: TokenBucket?
    internal var cachedHealthCounts: (storeGen: UInt64, cachedAt: Date, registered: Int, owned: Int)?
    private let maxRequestsPerMinutePerPubkey: Int
    private let maxTestPushesPerMinutePerPubkey: Int
    internal let preAuthPerIPCapacity: Double
    /// Set by `preAuthGlobalRatePerMinute`, which keeps its name from when this budget
    /// was charged before the signature check. See `refusalOfSignedRequest`.
    internal let signedGlobalCapacity: Double
    internal let newPubkeyPerIPPerHourCapacity: Double
    internal let newPubkeyGlobalPerHourCapacity: Double
    private let minRegisterPoWBits: Int
    internal let healthPerIPCapacity: Double
    internal let healthGlobalCapacity: Double
    internal let maxRateBuckets: Int
    internal static let healthCacheTTLSeconds: TimeInterval = 2.0
    private static let maxLegacySyncResponseBytes = 3_500_000
    internal static let nip98ReplayTTLSeconds: TimeInterval = TimeInterval(NIP98Verifier.maxClockSkewSeconds * 2 + 60)
    internal static let nip98PruneMinIntervalSeconds: TimeInterval = 30.0
    /// The replay cache looks for expired IDs only above this size. It has no upper limit.
    internal static let nip98PruneThreshold = 8_192
    public static let defaultMaxRateBuckets = 8_192
    internal static let maxPreAuthIPBuckets = 16_384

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

    /// The device token check is on unless `REGISTER_VERIFY_DEVICE_TOKEN` switches it off.
    public static func defaultVerifyDeviceTokenWithAPNs(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let raw = environment["REGISTER_VERIFY_DEVICE_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !(raw == "0" || raw == "false" || raw == "no")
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
        newPubkeyPerIPRatePerHour: Int = 20,
        newPubkeyGlobalRatePerHour: Int = 600,
        minRegisterPoWBits: Int = 0,
        healthPerIPRatePerMinute: Int? = nil,
        healthGlobalRatePerMinute: Int? = nil,
        maxRateBuckets: Int = PushGatewayRouter.defaultMaxRateBuckets,
        onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)? = nil,
        onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)? = nil,
        verifyDeviceTokenWithAPNs: Bool = false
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
        self.signedGlobalCapacity = Double(max(1, preAuthGlobalRatePerMinute))
        self.newPubkeyPerIPPerHourCapacity = Double(max(1, newPubkeyPerIPRatePerHour))
        self.newPubkeyGlobalPerHourCapacity = Double(max(1, newPubkeyGlobalRatePerHour))
        self.minRegisterPoWBits = max(0, min(32, minRegisterPoWBits))
        self.healthPerIPCapacity = Double(max(1, healthPerIPRatePerMinute ?? preAuthPerIPRatePerMinute))
        self.healthGlobalCapacity = Double(max(1, healthGlobalRatePerMinute ?? preAuthGlobalRatePerMinute))
        self.maxRateBuckets = max(1, maxRateBuckets)
        self.onRegisterReplicated = onRegisterReplicated
        self.onUnregisterReplicated = onUnregisterReplicated
        self.verifyDeviceTokenWithAPNs = verifyDeviceTokenWithAPNs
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
            return await handleRegister(request, now: now)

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

    /// Asks APNs about a device token with one silent push, the only check APNs offers.
    /// A device token is otherwise just hex of the right length, which costs nothing to
    /// make up. Only the answer "this token is not valid" counts as a rejection: when
    /// APNs cannot be reached or fails in another way, the registration goes ahead as it
    /// did before the check existed, so an APNs outage does not stop sign-ups.
    private func apnsRejectsToken(of device: DeviceRegistration, now: Date) async -> Bool {
        let result = try? await apns.sendWakeup(
            deviceToken: device.token,
            bundleID: device.bundleID,
            sandbox: device.sandbox,
            silentOnly: true,
            eventID: "registration-check",
            now: now
        )
        if case .invalidToken? = result {
            return true
        }
        return false
    }

    /// Drops a stored registration whose device token APNs no longer accepts, as a
    /// failed wake-up does. A pair that was never stored leaves no tombstone behind.
    private func removeRejectedRegistration(pubkeyHex: String, token: String, now: Date) {
        let isStored = store.devices(forPubkeyHex: pubkeyHex, now: now)
            .contains { $0.token.caseInsensitiveCompare(token) == .orderedSame }
        guard isStored else { return }
        let removed = store.unregister(pubkeyHex: pubkeyHex, token: token, now: now)
        onUnregisterReplicated?(pubkeyHex, token, now)
        if removed {
            onSubscriptionsChanged()
        }
    }

    private func handleRegister(_ request: HTTPRequest, now: Date) async -> HTTPResponse {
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
        let authPubkey = verified.pubkey
        if let refusal = refusalOfSignedRequest(
            eventID: verified.eventID,
            keyLimit: ("reg:\(authPubkey)", maxRequestsPerMinutePerPubkey),
            now: now
        ) {
            return refusal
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
        let lastUnregister = store.lastUnregister(ofPubkeyHex: authPubkey, token: cleanToken) ?? .distantPast
        if verifyDeviceTokenWithAPNs {
            if await apnsRejectsToken(of: device, now: now) {
                if !isExistingPubkey {
                    refundNewPubkeyGlobalToken()
                }
                removeRejectedRegistration(pubkeyHex: authPubkey, token: cleanToken, now: now)
                return HTTPResponse(statusCode: 400, json: ["error": "APNs does not accept this device token."])
            }
            // A cancelled check says nothing about the token, and the client is gone.
            guard !Task.isCancelled else {
                if !isExistingPubkey {
                    refundNewPubkeyGlobalToken()
                }
                return HTTPResponse(statusCode: 503, json: ["error": "The registration was cancelled."])
            }
        }
        let isNew: Bool
        let storedDevice: DeviceRegistration
        switch store.registerChecked(pubkeyHex: authPubkey, device: device, now: now, lastKnownUnregister: lastUnregister) {
        case .capacityReached:
            return HTTPResponse(statusCode: 503, json: ["error": "Gateway registration capacity reached."])
        case .tokenLimitReached:
            return HTTPResponse(statusCode: 429, json: ["error": "Device token registration limit reached."])
        case .unregisteredSince:
            // The user turned push off while the gateway waited for APNs.
            if !isExistingPubkey {
                refundNewPubkeyGlobalToken()
            }
            return HTTPResponse(statusCode: 409, json: ["error": "The device was unregistered in the meantime."])
        case .registered(let registeredAsNew, let effectiveDevice):
            isNew = registeredAsNew
            storedDevice = effectiveDevice
        }
        onRegisterReplicated?(authPubkey, storedDevice)
        if isNew {
            onSubscriptionsChanged()
        }
        PushGatewayIO.writeStdout("POST /v1/register -> 200 (sandbox=\(device.sandbox), registered=\(store.pubkeyCount))")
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
        let authPubkey = verified.pubkey

        struct UnregisterBody: Decodable {
            let token: String
            let pubkey: String
        }
        let payload = (try? JSONDecoder().decode(UnregisterBody.self, from: request.body))
            .flatMap { $0.pubkey.lowercased() == authPubkey ? $0 : nil }
        let cleanToken = payload?.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Removing a registration this machine holds never waits on the limits:
        // turning push off and the panic wipe depend on it, and every such removal needs
        // a registration that was charged when it was made. Only the request that removes
        // it passes this way. Any other request for the pair, at the same time or later,
        // is an unregister for a pair this machine does not hold: it only records a
        // tombstone and tells the other machines, so it is charged first.
        // A request with a bad body counts too, so the limits come before the body errors.
        var removed = false
        if let refusal = refusalOfSignedRequest(
            eventID: verified.eventID,
            keyLimit: ("unreg:\(authPubkey)", maxRequestsPerMinutePerPubkey),
            now: now,
            unmeteredIf: {
                guard let cleanToken, Self.isValidDeviceToken(cleanToken) else { return false }
                removed = store.unregister(pubkeyHex: authPubkey, token: cleanToken, onlyIfHeld: true, now: now)
                return removed
            }
        ) {
            return refusal
        }
        if removed {
            unmeteredUnregisterForTesting?()
        }
        guard let cleanToken else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid unregister body."])
        }
        guard Self.isValidDeviceToken(cleanToken) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid APNs device token format."])
        }

        if !removed {
            removed = store.unregister(pubkeyHex: authPubkey, token: cleanToken, now: now)
        }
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
        let authPubkey = verified.pubkey
        if let refusal = refusalOfSignedRequest(
            eventID: verified.eventID,
            keyLimit: ("test:\(authPubkey)", maxTestPushesPerMinutePerPubkey),
            now: now
        ) {
            return refusal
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

}
