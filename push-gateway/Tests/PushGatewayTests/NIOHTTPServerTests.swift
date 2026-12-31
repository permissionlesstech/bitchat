//
// NIOHTTPServerTests.swift
// PushGatewayTests
//

#if os(Linux)
import BitSecp256k1
import Crypto
import Dispatch
import Foundation
import FoundationNetworking
import Glibc
import Testing
@testable import PushGatewayCore

struct NIOHTTPServerTests {
    private final class LockedValue<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ initial: T) { self.storage = initial }
        var value: T {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    private func makeTestAPNS(
        sendRequest: APNSClient.RequestSender? = nil
    ) throws -> APNSClient {
        let p256 = P256.Signing.PrivateKey()
        return try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: sendRequest ?? { req in
                guard let url = req.url,
                      let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/2",
                        headerFields: nil
                      ) else {
                    throw URLError(.badURL)
                }
                return (Data(), resp)
            }
        )
    }

    private func connectLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        while true {
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                return fd
            }
            if errno == EINTR {
                continue
            }
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    private func sendAll(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return send(fd, base.advanced(by: sent), bytes.count - sent, Int32(MSG_NOSIGNAL))
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            sent += n
        }
    }

    private func readAllAndClose(_ fd: Int32) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { close(fd) }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = recv(fd, &buf, buf.count, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if n == 0 { break }
                    data.append(contentsOf: buf[0..<n])
                }
                continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
            }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollMs: Int = 5,
        _ condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(pollMs))
        }
    }

    private func makeSignedNIP98Header(
        method: String,
        urlString: String,
        body: Data,
        createdAt: Int
    ) throws -> (header: String, pubkeyHex: String) {
        let key = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let payloadHash = Data(SHA256.hash(data: body)).map { String(format: "%02x", $0) }.joined()
        let tags: [[String]] = [
            ["u", urlString],
            ["method", method],
            ["payload", payloadHash]
        ]
        let serialized: [Any] = [0, pubkeyHex, createdAt, NIP98Verifier.expectedKind, tags, ""]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let id = digest.map { String(format: "%02x", $0) }.joined()
        let sig = try key.sign(message: Array(digest), auxiliaryRand: [UInt8](repeating: 7, count: 32))
        let sigHex = sig.map { String(format: "%02x", $0) }.joined()
        let event: [String: Any] = [
            "id": id,
            "pubkey": pubkeyHex,
            "created_at": createdAt,
            "kind": NIP98Verifier.expectedKind,
            "tags": tags,
            "content": "",
            "sig": sigHex
        ]
        let eventData = try JSONSerialization.data(withJSONObject: event)
        return ("Nostr \(eventData.base64EncodedString())", pubkeyHex)
    }

    @Test("NIOHTTPServer serves /health with Cache-Control: no-store and X-Content-Type-Options: nosniff")
    func healthProbeAndSecurityHeaders() async throws {
        let apns = try makeTestAPNS()
        let store = RegistrationStore()
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            relayCountProvider: { 4 },
            connectedRelayCountProvider: { 3 },
            region: "iad",
            trustFlyClientIP: false
        )
        let server = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            numberOfThreads: 1
        )
        try server.startInBackground()
        defer { server.stop() }
        let port = server.boundPort
        #expect(port > 0)

        let fd = try connectLoopback(port: port)
        sendAll(fd, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
        _ = shutdown(fd, Int32(SHUT_WR))
        let reply = await readAllAndClose(fd)

        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        let lowerReply = reply.lowercased()
        #expect(lowerReply.contains("content-type: application/json\r\n"))
        #expect(lowerReply.contains("cache-control: no-store\r\n"))
        #expect(lowerReply.contains("x-content-type-options: nosniff\r\n"))
        #expect(lowerReply.contains("connection: close\r\n"))
        #expect(lowerReply.contains("content-length: "))

        let parts = reply.components(separatedBy: "\r\n\r\n")
        #expect(parts.count >= 2)
        let bodyData = Data(parts[1].utf8)
        let json = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(json["ok"] as? Bool == true)
        #expect(json["relays"] as? Int == 4)
        #expect(json["connected_relays"] as? Int == 3)
        #expect(json["region"] as? String == "iad")
    }

    @Test("NIOHTTPServer rejects oversized request bodies and headers with 413 Payload Too Large")
    func rejectsOversizedBodyAndHeadersWith413() async throws {
        let apns = try makeTestAPNS()
        let router = PushGatewayRouter(store: RegistrationStore(), apns: apns, trustFlyClientIP: false)

        // 1. Default 64 KiB public body cap: declared Content-Length > 64 KiB returns 413 immediately.
        let defaultServer = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            numberOfThreads: 1
        )
        try defaultServer.startInBackground()
        defer { defaultServer.stop() }
        let defaultPort = defaultServer.boundPort
        #expect(defaultPort > 0)

        let declaredFD = try connectLoopback(port: defaultPort)
        sendAll(declaredFD, "POST /v1/register HTTP/1.1\r\nHost: localhost\r\nContent-Length: 71680\r\n\r\n")
        let declaredReply = await readAllAndClose(declaredFD)
        #expect(declaredReply.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))
        let lowerDeclared = declaredReply.lowercased()
        #expect(lowerDeclared.contains("cache-control: no-store\r\n"))
        #expect(lowerDeclared.contains("x-content-type-options: nosniff\r\n"))

        // 2. Bounded body and header caps (kept within a single recv buffer so loopback never RSTs).
        let tightServer = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            maxPublicBodyBytes: 512,
            maxHeaderBytes: 512,
            numberOfThreads: 1
        )
        try tightServer.startInBackground()
        defer { tightServer.stop() }
        let tightPort = tightServer.boundPort
        #expect(tightPort > 0)

        let bodyFD = try connectLoopback(port: tightPort)
        let bigBody = String(repeating: "a", count: 600)
        sendAll(bodyFD, "POST /v1/register HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(bigBody.utf8.count)\r\n\r\n\(bigBody)")
        let bodyReply = await readAllAndClose(bodyFD)
        #expect(bodyReply.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))

        let headerFD = try connectLoopback(port: tightPort)
        let bigHeader = String(repeating: "x", count: 700)
        sendAll(headerFD, "GET /health HTTP/1.1\r\nHost: localhost\r\nX-Pad: \(bigHeader)\r\n\r\n")
        let headerReply = await readAllAndClose(headerFD)
        #expect(headerReply.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))
    }

    @Test(
        "NIOHTTPServer applies the header limit after blank lines before the request line",
        arguments: ["\r\n", "\r\n\r\n", "\n\n", "\r\n\n"]
    )
    func appliesHeaderLimitAfterLeadingBlankLines(blankLines: String) async throws {
        let router = PushGatewayRouter(
            store: RegistrationStore(),
            apns: try makeTestAPNS(),
            trustFlyClientIP: false
        )
        let server = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            maxHeaderBytes: 512,
            numberOfThreads: 1
        )
        try server.startInBackground()
        defer { server.stop() }

        let largeFD = try connectLoopback(port: server.boundPort)
        let padding = String(repeating: "x", count: 700)
        sendAll(largeFD, "\(blankLines)GET /health HTTP/1.1\r\nHost: localhost\r\nX-Pad: \(padding)\r\n\r\n")
        let largeReply = await readAllAndClose(largeFD)
        #expect(largeReply.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))

        // The parser skips the blank lines, so a request below the limit still works.
        let smallFD = try connectLoopback(port: server.boundPort)
        sendAll(smallFD, "\(blankLines)GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
        let smallReply = await readAllAndClose(smallFD)
        #expect(smallReply.hasPrefix("HTTP/1.1 200 OK\r\n"))

        // The blank lines count too, so a client cannot send them without end.
        // All of them fit in one recv buffer, so loopback never RSTs.
        let blankFD = try connectLoopback(port: server.boundPort)
        sendAll(blankFD, String(repeating: blankLines, count: 300))
        let blankReply = await readAllAndClose(blankFD)
        #expect(blankReply.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))
    }

    /// `main.swift` passes no connection limits on Linux, so these defaults are what ships.
    @Test("NIOHTTPServer accepts 16 connections from one address by default and refuses the next one")
    func defaultLimitAcceptsSixteenConnectionsPerAddress() async throws {
        let router = PushGatewayRouter(
            store: RegistrationStore(),
            apns: try makeTestAPNS(),
            trustFlyClientIP: false
        )
        let server = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            // Out of reach, so only the connection limit can close a socket.
            readDeadlineSeconds: 3600,
            idleReadTimeoutSeconds: 3600,
            // One thread, so the server takes the connections in the order they were opened.
            numberOfThreads: 1
        )
        try server.startInBackground()
        defer { server.stop() }
        let request = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n"

        var accepted: [Int32] = []
        for _ in 0..<16 {
            accepted.append(try connectLoopback(port: server.boundPort))
        }
        let refused = try connectLoopback(port: server.boundPort)
        sendAll(refused, request)
        // The server closes the refused socket without an answer.
        #expect(await readAllAndClose(refused) == "")

        for fd in accepted {
            sendAll(fd, request)
            let reply = await readAllAndClose(fd)
            #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        }
    }

    @Test("NIOHTTPServer rejects duplicate Fly-Client-IP, duplicate auth/Host headers, and Transfer-Encoding with 400")
    func rejectsDuplicateFlyClientIPAndSmugglingHeadersWith400() async throws {
        let apns = try makeTestAPNS()
        let router = PushGatewayRouter(
            store: RegistrationStore(),
            apns: apns,
            clusterAuthToken: "secret-cluster-token",
            trustFlyClientIP: true
        )
        let server = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            numberOfThreads: 1
        )
        try server.startInBackground()
        defer { server.stop() }
        let port = server.boundPort
        #expect(port > 0)

        let badRequests: [String] = [
            "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 203.0.113.1\r\nFly-Client-IP: 203.0.113.2\r\n\r\n",
            "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 203.0.113.1, 203.0.113.2\r\n\r\n",
            "GET /health HTTP/1.1\r\nHost: a.example\r\nHost: b.example\r\n\r\n",
            "POST /v1/register HTTP/1.1\r\nHost: a.example\r\nAuthorization: Nostr a\r\nAuthorization: Nostr b\r\n\r\n",
            "POST /internal/sync HTTP/1.1\r\nHost: a.example\r\nX-Cluster-Auth: a\r\nX-Cluster-Auth: b\r\n\r\n",
            "POST /v1/register HTTP/1.1\r\nHost: a.example\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
        ]

        for req in badRequests {
            let fd = try connectLoopback(port: port)
            sendAll(fd, req)
            let reply = await readAllAndClose(fd)
            #expect(reply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))
            let lower = reply.lowercased()
            #expect(lower.contains("cache-control: no-store\r\n"))
            #expect(lower.contains("x-content-type-options: nosniff\r\n"))
        }
    }

    @Test("NIOHTTPServer enforces per-IP connection cap post-header behind trusted Fly proxy")
    func enforcesPerIPConnectionCapBehindTrustedProxy() async throws {
        let apns = try makeTestAPNS()
        let router = PushGatewayRouter(
            store: RegistrationStore(),
            apns: apns,
            trustFlyClientIP: true,
            preAuthPerIPRatePerMinute: 500,
            preAuthGlobalRatePerMinute: 1_000
        )
        let server = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            maxConcurrentConnections: 24,
            maxConnectionsPerIP: 2,
            readDeadlineSeconds: 15.0,
            idleReadTimeoutSeconds: 10.0,
            numberOfThreads: 2
        )
        try server.startInBackground()
        defer { server.stop() }
        let port = server.boundPort
        #expect(port > 0)

        // 6 concurrent sockets from distinct Fly-Client-IPs all succeed despite sharing 127.0.0.1.
        var distinctFDs: [Int32] = []
        for _ in 0..<6 {
            distinctFDs.append(try connectLoopback(port: port))
        }
        for (idx, fd) in distinctFDs.enumerated() {
            let req = "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 203.0.113.\(idx + 10)\r\n\r\n"
            sendAll(fd, req)
        }
        for fd in distinctFDs {
            let reply = await readAllAndClose(fd)
            #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        }

        // Hold 2 partial-body POST connections from ONE Fly-Client-IP; 3rd from same IP gets 429.
        let hold1 = try connectLoopback(port: port)
        let hold2 = try connectLoopback(port: port)
        defer {
            close(hold1)
            close(hold2)
        }
        let partialReq = "POST /v1/register HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 198.51.100.99\r\nContent-Length: 32\r\n\r\n"
        sendAll(hold1, partialReq)
        sendAll(hold2, partialReq)
        try await Task.sleep(for: .milliseconds(50))

        let thirdSameIP = try connectLoopback(port: port)
        sendAll(thirdSameIP, "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 198.51.100.99\r\n\r\n")
        let thirdReply = await readAllAndClose(thirdSameIP)
        #expect(thirdReply.hasPrefix("HTTP/1.1 429 Too Many Requests\r\n"))

        // Different Fly-Client-IP still succeeds immediately.
        let otherFD = try connectLoopback(port: port)
        sendAll(otherFD, "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 198.51.100.100\r\n\r\n")
        let otherReply = await readAllAndClose(otherFD)
        #expect(otherReply.hasPrefix("HTTP/1.1 200 OK\r\n"))
    }

    @Test("NIOHTTPServer graceful shutdown drains in-flight requests and closes idle sockets promptly")
    func gracefulShutdownDrainsInFlightRequestAndClosesIdleSockets() async throws {
        let now = Date()
        let apnsEntered = LockedValue(false)
        let apns = try makeTestAPNS { req in
            apnsEntered.value = true
            try? await Task.sleep(for: .milliseconds(150))
            guard let url = req.url,
                  let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: nil
                  ) else {
                throw URLError(.badURL)
            }
            return (Data(), resp)
        }

        let origin = "https://bitchat-push.fly.dev"
        let (authHeader, pubkeyHex) = try makeSignedNIP98Header(
            method: "POST",
            urlString: "\(origin)/v1/test-push",
            body: Data(),
            createdAt: Int(now.timeIntervalSince1970)
        )
        let store = RegistrationStore()
        store.register(
            pubkeyHex: pubkeyHex,
            device: DeviceRegistration(
                token: String(repeating: "ab", count: 32),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: now
            ),
            now: now
        )
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: [origin],
            trustFlyClientIP: false
        )
        let server = NIOHTTPServer(
            port: 0,
            router: router,
            bindHost: "127.0.0.1",
            readDeadlineSeconds: 10.0,
            idleReadTimeoutSeconds: 10.0,
            shutdownDrainTimeoutSeconds: 3.0,
            numberOfThreads: 1
        )
        try server.startInBackground()
        defer { server.stop() }
        let port = server.boundPort
        #expect(port > 0)

        // Open an idle socket that sends zero bytes so shutdown must close it immediately
        // instead of stalling for the full 3s drain timeout.
        let idleFD = try connectLoopback(port: port)
        defer { close(idleFD) }

        let reqFD = try connectLoopback(port: port)
        let testPushReq = "POST /v1/test-push HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nAuthorization: \(authHeader)\r\nContent-Length: 0\r\n\r\n"
        sendAll(reqFD, testPushReq)

        try await waitUntil(timeout: 2.0) { apnsEntered.value }
        #expect(apnsEntered.value == true)

        let stopFinished = LockedValue(false)
        let stopStartedAt = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            server.stop()
            stopFinished.value = true
        }

        // In-flight request MUST still complete with its full 200 OK JSON response.
        let reply = await readAllAndClose(reqFD)
        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        let parts = reply.components(separatedBy: "\r\n\r\n")
        #expect(parts.count >= 2)
        let json = try #require(JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any])
        #expect(json["ok"] as? Bool == true)
        #expect(json["delivered"] as? Int == 1)

        try await waitUntil(timeout: 2.0) { stopFinished.value }
        #expect(stopFinished.value == true)
        #expect(Date().timeIntervalSince(stopStartedAt) < 2.0)

        // Calling stop() again is idempotent.
        server.stop()
    }
}
#endif
