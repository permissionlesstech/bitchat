//
// RejectionTallyTests.swift
// PushGatewayTests
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import PushGatewayCore

// Each test compares the full line. So a line with a client IP, a pubkey or a
// device token also fails these tests.
struct RejectionTallyTests {
    private final class LockedList<Element: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Element] = []
        func append(_ value: Element) { lock.withLock { values.append(value) } }
        var snapshot: [Element] { lock.withLock { values } }
    }

    private let start = Date(timeIntervalSince1970: 1_750_000_000)

    @Test func firstRejectionGivesALineAtOnce() {
        let tally = RejectionTally()
        #expect(tally.record(status: 429, now: start) == "rejected: 401=0 429=1 503=0")
    }

    @Test func rejectionInsideTheIntervalGivesNoLine() {
        let tally = RejectionTally()
        _ = tally.record(status: 429, now: start)
        #expect(tally.record(status: 401, now: start.addingTimeInterval(1)) == nil)
        #expect(tally.record(status: 503, now: start.addingTimeInterval(59.9)) == nil)
    }

    @Test func lineAfterTheIntervalHoldsTheCountsSinceTheLastLine() {
        let tally = RejectionTally()
        _ = tally.record(status: 429, now: start)
        #expect(tally.record(status: 401, now: start.addingTimeInterval(1)) == nil)
        #expect(tally.record(status: 429, now: start.addingTimeInterval(60)) == "rejected: 401=1 429=1 503=0")
    }

    @Test func countsResetAfterALine() {
        let tally = RejectionTally()
        #expect(tally.record(status: 429, now: start) == "rejected: 401=0 429=1 503=0")
        #expect(tally.record(status: 503, now: start.addingTimeInterval(60)) == "rejected: 401=0 429=0 503=1")
    }

    @Test func otherStatusesAreNotCountedAndGiveNoLine() {
        let tally = RejectionTally()
        for status in [200, 400, 404, 413, 502] {
            #expect(tally.record(status: status, now: start) == nil)
        }
        // The statuses above did not start an interval. So this line comes at once.
        #expect(tally.record(status: 503, now: start.addingTimeInterval(1)) == "rejected: 401=0 429=0 503=1")

        // After the interval, only a counted status gives the next line.
        #expect(tally.record(status: 401, now: start.addingTimeInterval(2)) == nil)
        #expect(tally.record(status: 200, now: start.addingTimeInterval(120)) == nil)
        #expect(tally.record(status: 429, now: start.addingTimeInterval(120)) == "rejected: 401=1 429=1 503=0")
    }

    @Test func serverLogsOneLineForARateLimitedRequest() async throws {
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation
            )
        )
        let router = PushGatewayRouter(store: RegistrationStore(), apns: apns, healthPerIPRatePerMinute: 1)
        let lines = LockedList<String>()
        // The test does not start this server. It uses only the closure of the server.
        let server = POSIXHTTPServer(port: 0, router: router, logLine: { lines.append($0) })

        let accepted = try await exchangeHealth(router: router, noteAnswer: server.noteAnswer)
        #expect(accepted.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(lines.snapshot.isEmpty)

        let rejected = try await exchangeHealth(router: router, noteAnswer: server.noteAnswer)
        #expect(rejected.hasPrefix("HTTP/1.1 429 Too Many Requests\r\n"))
        #expect(lines.snapshot == ["rejected: 401=0 429=1 503=0"])
    }

    /// Sends `GET /health` through the connection code of the server and
    /// returns the answer. It uses a local socket pair, so it needs no network.
    /// The server closes the socket after it calls `noteAnswer`. So the log
    /// sink is up to date when this function returns.
    private func exchangeHealth(
        router: PushGatewayRouter,
        noteAnswer: @escaping @Sendable (Int) -> Void
    ) async throws -> String {
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, streamType, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let clientFD = fds[0]
        let serverFD = fds[1]

        let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.rejection-test-io")
        ioQueue.async {
            POSIXHTTPServer.processConnectionOnIOQueue(
                fd: serverFD,
                peerIP: "127.0.0.1",
                router: router,
                ioQueue: ioQueue,
                limiter: POSIXHTTPServer.ConnectionLimiter(maxTotal: 1, maxPerIP: 1),
                noteAnswer: noteAnswer
            )
        }

        let request = Array("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        #expect(send(clientFD, request, request.count, 0) == request.count)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                defer { close(clientFD) }
                var reply = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = recv(clientFD, &buffer, buffer.count, 0)
                    if count < 0, errno == EINTR { continue }
                    if count <= 0 { break }
                    reply.append(contentsOf: buffer[0..<count])
                }
                continuation.resume(returning: String(data: reply, encoding: .utf8) ?? "")
            }
        }
    }
}
