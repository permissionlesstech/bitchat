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

    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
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
    private let store: RegistrationStore
    private let apns: APNSClient
    private let allowedOrigins: Set<String>
    private let allowedBundleIDs: Set<String>
    private let clusterAuthToken: String?
    private let region: String?
    private let onSubscriptionsChanged: @Sendable () -> Void
    private let relayCountProvider: @Sendable () -> Int
    private let clusterPeerCountProvider: @Sendable () -> Int
    private let ownedPubkeyCountProvider: (@Sendable () -> Int)?
    private let onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)?
    private let onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)?

    private let guardLock = NSLock()
    private var seenNIP98EventIDs: [String: Date] = [:]
    private var rateBuckets: [String: [Date]] = [:]
    private let maxRequestsPerMinutePerPubkey: Int
    private let maxTestPushesPerMinutePerPubkey: Int
    private static let nip98ReplayTTLSeconds: TimeInterval = TimeInterval(NIP98Verifier.maxClockSkewSeconds * 2 + 60)
    private static let maxSeenNIP98Events = 16_384
    private static let maxRateBuckets = 8_192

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
        maxRequestsPerMinutePerPubkey: Int = 30,
        maxTestPushesPerMinutePerPubkey: Int = 5,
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
        self.relayCountProvider = relayCountProvider
        self.onSubscriptionsChanged = onSubscriptionsChanged
        self.clusterPeerCountProvider = clusterPeerCountProvider
        self.ownedPubkeyCountProvider = ownedPubkeyCountProvider
        self.maxRequestsPerMinutePerPubkey = max(1, maxRequestsPerMinutePerPubkey)
        self.maxTestPushesPerMinutePerPubkey = max(1, maxTestPushesPerMinutePerPubkey)
        self.onRegisterReplicated = onRegisterReplicated
        self.onUnregisterReplicated = onUnregisterReplicated
    }

    internal func isAuthorizedInternalSyncHeader(path: String, headers: [String: String]) -> Bool {
        guard path == "/internal/sync",
              let expectedToken = clusterAuthToken, !expectedToken.isEmpty,
              headers["fly-client-ip"] == nil,
              let provided = headers[ClusterAuth.headerName] else {
            return false
        }
        return ClusterAuth.constantTimeEqual(provided, expectedToken)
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

    public func handle(_ request: HTTPRequest, now: Date = Date()) async -> HTTPResponse {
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
            return handleRegister(request, now: now)

        case ("POST", "/v1/unregister"):
            return handleUnregister(request, now: now)

        case ("POST", "/v1/test-push"):
            return await handleTestPush(request, now: now)

        case ("POST", "/internal/register"):
            return handleInternalRegister(request, now: now)

        case ("POST", "/internal/unregister"):
            return handleInternalUnregister(request, now: now)

        case ("POST", "/internal/sync"):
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
        if store.applyRemoteRegister(pubkeyHex: payload.pubkey, device: payload.device, now: now) {
            onSubscriptionsChanged()
        }
        return HTTPResponse(statusCode: 200, json: ["ok": true])
    }

    private func handleInternalUnregister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        if let authError = verifyInternalAuth(request) { return authError }
        guard let payload = try? JSONDecoder().decode(ClusterUnregisterPayload.self, from: request.body) else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid internal unregister payload."])
        }
        if store.applyRemoteUnregister(
            pubkeyHex: payload.pubkey,
            token: payload.token,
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
        switch store.registerAtomically(pubkeyHex: authPubkey, device: device, now: now) {
        case .registered(let isNewPubkey, let effectiveDevice):
            isNew = isNewPubkey
            storedDevice = effectiveDevice
        case .capacityExceeded:
            return HTTPResponse(statusCode: 503, json: ["error": "Gateway registration capacity reached."])
        }
        onRegisterReplicated?(authPubkey, storedDevice)
        if isNew {
            onSubscriptionsChanged()
        }
        print("POST /v1/register -> 200 (sandbox=\(device.sandbox), registered=\(store.pubkeyCount))")
        return HTTPResponse(statusCode: 200, json: ["ok": true, "sandbox": device.sandbox])
    }

    private func handleUnregister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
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

    /// Parses a raw HTTP/1.1 request buffer.
    public static func parseHTTPRequest(_ raw: Data) -> HTTPRequest? {
        guard let headerRange = raw.range(of: Data("\r\n\r\n".utf8)),
              let headerString = String(data: raw[..<headerRange.lowerBound], encoding: .utf8) else {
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
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }
}

public final class POSIXHTTPServer: @unchecked Sendable {
    private let port: UInt16
    private let router: PushGatewayRouter
    private var serverFD: Int32 = -1
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-io", attributes: .concurrent)
    private let connectionSemaphore: DispatchSemaphore

    private static let maxPublicBodyBytes = 64 * 1024
    private static let maxInternalSyncBodyBytes = 4 * 1024 * 1024
    private static let maxHeaderBytes = 16 * 1024
    private static let maxConcurrentConnections = 64
    private static let totalReadDeadlineSeconds: TimeInterval = 5.0
    private static let totalWriteDeadlineSeconds: TimeInterval = 5.0

    public init(port: UInt16, router: PushGatewayRouter, maxConcurrentConnections: Int = 64) {
        self.port = port
        self.router = router
        self.connectionSemaphore = DispatchSemaphore(value: max(1, maxConcurrentConnections))
    }

    public func startBlocking() throws {
        serverFD = try createListeningSocket(port: port)

        while true {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(serverFD, $0, &clientLen)
                }
            }
            guard clientFD >= 0 else { continue }
            guard connectionSemaphore.wait(timeout: .now()) == .success else {
                // Shed excess connections immediately instead of queueing unbounded sockets.
                close(clientFD)
                continue
            }
            let router = self.router
            let semaphore = self.connectionSemaphore
            let ioQueue = self.ioQueue
            ioQueue.async {
                Self.processConnectionOnIOQueue(
                    fd: clientFD,
                    router: router,
                    ioQueue: ioQueue,
                    semaphore: semaphore
                )
            }
        }
    }

    /// Creates a dual-stack IPv6 (`::` with `IPV6_V6ONLY = 0`) listening socket so both
    /// Fly.io 6PN IPv6 peers and IPv4 edge-proxy traffic are accepted on the same port.
    /// Falls back cleanly to IPv4 (`0.0.0.0`) if IPv6 is unavailable on the host.
    private func createListeningSocket(port: UInt16) throws -> Int32 {
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif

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
    private static func processConnectionOnIOQueue(
        fd: Int32,
        router: PushGatewayRouter,
        ioQueue: DispatchQueue,
        semaphore: DispatchSemaphore
    ) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let readResult = readHTTPRequest(fd: fd, router: router, deadlineSeconds: totalReadDeadlineSeconds)
        switch readResult {
        case .payloadTooLarge:
            let response = HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
            writeResponseAndClose(fd: fd, response: response)
            semaphore.signal()
        case .malformed:
            let response = HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
            writeResponseAndClose(fd: fd, response: response)
            semaphore.signal()
        case .timedOut:
            close(fd)
            semaphore.signal()
        case .request(let req):
            Task {
                let response = await router.handle(req)
                ioQueue.async {
                    Self.writeResponseAndClose(fd: fd, response: response)
                    semaphore.signal()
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
                let headerText = String(data: buffer[..<headerRange.lowerBound], encoding: .utf8) ?? ""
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
        guard let req = PushGatewayRouter.parseHTTPRequest(exactRequestData) else {
            return .malformed
        }
        return .request(req)
    }

    private static func writeResponseAndClose(fd: Int32, response: HTTPResponse) {
        defer { close(fd) }
        let header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(response.body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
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
