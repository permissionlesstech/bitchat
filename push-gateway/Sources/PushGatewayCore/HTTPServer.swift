//
// HTTPServer.swift
// PushGatewayCore
//
// Zero-dependency POSIX TCP HTTP/1.1 server for the BitChat Push Gateway:
// - GET  /health        (status & counts; never exposes pubkeys or tokens)
// - POST /v1/register   (NIP-98 authenticated device token registration)
// - POST /v1/unregister (NIP-98 authenticated removal)
// - POST /v1/test-push  (NIP-98 authenticated immediate test push via APNs)
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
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

    public init(statusCode: Int, json: [String: Any]) {
        self.statusCode = statusCode
        self.body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
    }

    public var statusText: String {
        switch statusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 502: return "Bad Gateway"
        default: return "Error"
        }
    }
}

public final class PushGatewayRouter: @unchecked Sendable {
    private let store: RegistrationStore
    private let apns: APNSClient
    private let allowedOrigins: Set<String>
    private let onSubscriptionsChanged: @Sendable () -> Void
    private let relayCountProvider: @Sendable () -> Int

    public init(
        store: RegistrationStore,
        apns: APNSClient,
        allowedOrigins: Set<String> = [],
        relayCountProvider: @escaping @Sendable () -> Int = { 0 },
        onSubscriptionsChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.store = store
        self.apns = apns
        self.allowedOrigins = Set(allowedOrigins.compactMap { NIP98Verifier.normalizedOrigin(from: $0) })
        self.relayCountProvider = relayCountProvider
        self.onSubscriptionsChanged = onSubscriptionsChanged
    }

    public func handle(_ request: HTTPRequest, now: Date = Date()) async -> HTTPResponse {
        switch (request.method.uppercased(), request.path) {
        case ("GET", "/health"):
            return HTTPResponse(statusCode: 200, json: [
                "ok": true,
                "registered_pubkeys": store.pubkeyCount,
                "relays": relayCountProvider()
            ])

        case ("POST", "/v1/register"):
            return handleRegister(request, now: now)

        case ("POST", "/v1/unregister"):
            return handleUnregister(request, now: now)

        case ("POST", "/v1/test-push"):
            return await handleTestPush(request, now: now)

        default:
            return HTTPResponse(statusCode: 404, json: ["error": "Not found"])
        }
    }

    private func handleRegister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        let authPubkey: String
        do {
            authPubkey = try NIP98Verifier.verify(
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

        struct RegisterBody: Decodable {
            let platform: String?
            let token: String
            let pubkey: String
            let bundle_id: String?
            let sandbox: Bool?
            let silent_only: Bool?
        }

        guard let payload = try? JSONDecoder().decode(RegisterBody.self, from: request.body),
              payload.pubkey.lowercased() == authPubkey,
              !payload.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid registration body or pubkey mismatch."])
        }

        let device = DeviceRegistration(
            token: payload.token.trimmingCharacters(in: .whitespacesAndNewlines),
            platform: payload.platform ?? "ios",
            bundleID: payload.bundle_id,
            sandbox: payload.sandbox ?? false,
            silentOnly: payload.silent_only ?? false,
            updatedAt: now
        )
        let isNew = store.register(pubkeyHex: authPubkey, device: device, now: now)
        if isNew {
            onSubscriptionsChanged()
        }
        print("POST /v1/register -> 200 (sandbox=\(device.sandbox), registered=\(store.pubkeyCount))")
        return HTTPResponse(statusCode: 200, json: ["ok": true, "sandbox": device.sandbox])
    }

    private func handleUnregister(_ request: HTTPRequest, now: Date) -> HTTPResponse {
        let authPubkey: String
        do {
            authPubkey = try NIP98Verifier.verify(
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

        struct UnregisterBody: Decodable {
            let token: String
            let pubkey: String
        }
        guard let payload = try? JSONDecoder().decode(UnregisterBody.self, from: request.body),
              payload.pubkey.lowercased() == authPubkey else {
            return HTTPResponse(statusCode: 400, json: ["error": "Invalid unregister body."])
        }

        if store.unregister(pubkeyHex: authPubkey, token: payload.token) {
            onSubscriptionsChanged()
        }
        return HTTPResponse(statusCode: 200, json: ["ok": true])
    }

    private func handleTestPush(_ request: HTTPRequest, now: Date) async -> HTTPResponse {
        let authPubkey: String
        do {
            authPubkey = try NIP98Verifier.verify(
                authorizationHeader: request.header("authorization"),
                expectedMethod: "POST",
                expectedPath: "/v1/test-push",
                allowedOrigins: allowedOrigins,
                requestHost: request.header("host"),
                requestBody: request.body,
                now: now
            )
        } catch {
            return HTTPResponse(statusCode: 401, json: ["error": error.localizedDescription])
        }

        let devices = store.devices(forPubkeyHex: authPubkey, now: now)
        guard !devices.isEmpty else {
            return HTTPResponse(statusCode: 404, json: ["error": "No registered device for this pubkey."])
        }

        var delivered = 0
        var lastError: String?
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
                    store.unregister(pubkeyHex: authPubkey, token: device.token)
                case .failed(let code, let reason):
                    lastError = "APNs \(code): \(reason)"
                }
            } catch {
                lastError = error.localizedDescription
            }
        }
        if delivered > 0 {
            return HTTPResponse(statusCode: 200, json: ["ok": true, "delivered": delivered])
        }
        return HTTPResponse(statusCode: 502, json: ["ok": false, "error": lastError ?? "APNs delivery failed"])
    }

    /// Parses a raw HTTP/1.1 request buffer (bounded to 64 KiB).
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

    public init(port: UInt16, router: PushGatewayRouter) {
        self.port = port
        self.router = router
    }

    public func startBlocking() throws {
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        serverFD = socket(AF_INET, streamType, 0)
        guard serverFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var opt: Int32 = 1
        setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if !os(Linux)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(serverFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard listen(serverFD, 64) == 0 else {
            close(serverFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(serverFD, $0, &clientLen)
                }
            }
            guard clientFD >= 0 else { continue }
            Task.detached { [router] in
                await Self.handleConnection(fd: clientFD, router: router)
            }
        }
    }

    private static func handleConnection(fd: Int32, router: PushGatewayRouter) async {
        defer { close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let maxRequestBytes = 64 * 1024

        while buffer.count < maxRequestBytes {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
                let contentLength = Self.extractContentLength(from: headerText)
                let bodySoFar = buffer.count - headerEnd.upperBound
                if bodySoFar >= contentLength { break }
            }
        }

        let response: HTTPResponse
        if let req = PushGatewayRouter.parseHTTPRequest(buffer) {
            response = await router.handle(req)
        } else {
            response = HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
        }

        let header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(response.body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        wire.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            _ = send(fd, base, wire.count, 0)
        }
    }

    private static func extractContentLength(from headerText: String) -> Int {
        for line in headerText.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:"),
               let val = Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) {
                return max(0, min(val, 64 * 1024))
            }
        }
        return 0
    }
}
