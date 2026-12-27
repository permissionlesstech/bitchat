import CryptoKit
import Foundation
import Network
import os
import Testing
import Tor
@testable import bitchat

struct NostrRelayPolicyTests {

    // MARK: - NostrRelayEOSETracker

    @Test func eoseTrackerCompletesOnceSubscribedRelaysAnswerIgnoringUnconnectedTargets() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 1,
            allowsGrace: false,
            callback: {}
        )
        #expect(!tracker.isComplete)
        let firstSubscribed = tracker.markSubscribed(relayURL: "wss://a.example")
        #expect(firstSubscribed)
        let duplicateSubscribed = tracker.markSubscribed(relayURL: "wss://a.example")
        #expect(!duplicateSubscribed)
        #expect(!tracker.isComplete)

        tracker.recordEOSE(from: "wss://a.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerCompletesWhenAllTargetsDropBeforeSending() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 2,
            allowsGrace: false,
            callback: {}
        )
        tracker.dropRelay("wss://a.example")
        #expect(!tracker.isComplete)
        tracker.dropRelay("wss://b.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerAcceptsEOSEWithoutPriorMarkSubscribed() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example"],
            epoch: 3,
            allowsGrace: true,
            callback: {}
        )
        tracker.recordEOSE(from: "wss://a.example")
        #expect(tracker.didSend)
        #expect(tracker.receivedEOSE)
        #expect(tracker.isComplete)
        let shouldScheduleGrace = tracker.consumeGraceSchedule()
        #expect(!shouldScheduleGrace)
    }

    @Test func eoseTrackerSchedulesGraceOnceWhenStragglerRemains() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example", "wss://c.example"],
            epoch: 4,
            allowsGrace: true,
            callback: {}
        )
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.markSubscribed(relayURL: "wss://b.example")
        tracker.markSubscribed(relayURL: "wss://c.example")
        let graceBeforeEOSE = tracker.consumeGraceSchedule()
        #expect(!graceBeforeEOSE)

        tracker.recordEOSE(from: "wss://a.example")
        #expect(!tracker.isComplete)
        let firstGrace = tracker.consumeGraceSchedule()
        #expect(firstGrace)
        let duplicateGrace = tracker.consumeGraceSchedule()
        #expect(!duplicateGrace)

        tracker.recordEOSE(from: "wss://b.example")
        #expect(!tracker.isComplete)
        let graceAfterSecondEOSE = tracker.consumeGraceSchedule()
        #expect(!graceAfterSecondEOSE)
    }

    @Test func eoseTrackerNeverSchedulesGraceWithoutOptIn() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 7,
            allowsGrace: false,
            callback: {}
        )
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.markSubscribed(relayURL: "wss://b.example")
        tracker.recordEOSE(from: "wss://a.example")
        #expect(!tracker.isComplete)
        let grace = tracker.consumeGraceSchedule()
        #expect(!grace)
        #expect(!tracker.graceScheduled)

        tracker.recordEOSE(from: "wss://b.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerFailedSendClearsDidSendWhileOtherTargetsConnect() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 5,
            allowsGrace: false,
            callback: {}
        )
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.markSendFailed(relayURL: "wss://a.example")
        #expect(!tracker.didSend)
        #expect(!tracker.isComplete)

        tracker.markSubscribed(relayURL: "wss://b.example")
        tracker.recordEOSE(from: "wss://b.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerIgnoresUnsolicitedEOSEFromUntrackedRelay() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example"],
            epoch: 6,
            allowsGrace: false,
            callback: {}
        )
        tracker.recordEOSE(from: "wss://rogue.example")
        #expect(!tracker.didSend)
        #expect(!tracker.receivedEOSE)
        #expect(!tracker.isComplete)
    }

    // MARK: - NostrRelayBackoffPolicy

    @Test func backoffPolicyAppliesExponentialCapAndSymmetricJitter() {
        let policy = NostrRelayBackoffPolicy(
            initialBackoffInterval: 2.0,
            maxBackoffInterval: 10.0,
            backoffMultiplier: 2.0,
            maxReconnectAttempts: 5,
            jitterRatio: 0.25,
            failureCooldownSeconds: 300
        )

        let firstLow = policy.backoffInterval(forAttempt: 1, jitterUnit: 0.0)
        #expect(firstLow.base == 2.0)
        #expect(firstLow.jittered == 1.5)

        let firstHigh = policy.backoffInterval(forAttempt: 1, jitterUnit: 1.0)
        #expect(firstHigh.base == 2.0)
        #expect(firstHigh.jittered == 2.5)

        let capped = policy.backoffInterval(forAttempt: 10, jitterUnit: 0.5)
        #expect(capped.base == 10.0)
        #expect(capped.jittered == 10.0)
    }

    @Test func backoffPolicyClassifiesPermanentErrorsAndDecaysAfterCooldown() {
        let policy = NostrRelayBackoffPolicy.default
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let badServer = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        #expect(policy.isPermanentDisconnectError(badServer))
        #expect(!policy.isPermanentDisconnectError(timeout))

        #expect(
            policy.isPermanentlyFailed(
                reconnectAttempts: 1,
                lastError: badServer,
                lastDisconnectedAt: now.addingTimeInterval(-10),
                now: now
            )
        )

        // Past cooldown, failure decays so the relay gets another chance.
        #expect(
            !policy.isPermanentlyFailed(
                reconnectAttempts: policy.maxReconnectAttempts,
                lastError: badServer,
                lastDisconnectedAt: now.addingTimeInterval(-policy.failureCooldownSeconds),
                now: now
            )
        )
    }

    @Test func backoffPolicyRetriesBadServerResponseOverTorWhileKeepingDNSPermanent() {
        let policy = NostrRelayBackoffPolicy.default
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let badServer = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let cannotFindHost = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)

        // Over Tor, a single exit node returning -1011 must retry with backoff instead of instant ban.
        #expect(!policy.isPermanentDisconnectError(badServer, viaTor: true))
        #expect(
            !policy.isPermanentlyFailed(
                reconnectAttempts: 1,
                lastError: badServer,
                lastDisconnectedAt: now.addingTimeInterval(-10),
                now: now,
                viaTor: true
            )
        )

        // DNS host-not-found stays permanent even over Tor.
        #expect(
            policy.isPermanentlyFailed(
                reconnectAttempts: 1,
                lastError: cannotFindHost,
                lastDisconnectedAt: now.addingTimeInterval(-10),
                now: now,
                viaTor: true
            )
        )
    }

    @Test func diagnosticDescriptionClarifiesTorSOCKS5BadURL() {
        let badURL = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL)
        let torMessage = NostrRelayManager.diagnosticDescription(for: badURL, viaTor: true)
        #expect(torMessage.contains("SOCKS5"))
        #expect(torMessage.contains("-1000"))

        let directMessage = NostrRelayManager.diagnosticDescription(for: badURL, viaTor: false)
        #expect(directMessage == badURL.localizedDescription)
    }

    // MARK: - WebSocket HTTP Redirect Blocking

    @Test("Adapter blocks HTTP redirects across 3xx, http, relative, TorURLSessionAdapter, and rotation while preserving 101 upgrades")
    func webSocketAdapterBlocksHTTPRedirectsAndPreservesUpgrade() async throws {
        let redirectSpec = OSAllocatedUnfairLock(initialState: (status: 302, location: "/target"))
        let targetHits = OSAllocatedUnfairLock(initialState: 0)
        let socksHits = OSAllocatedUnfairLock(initialState: 0)
        let queue = DispatchQueue(label: "bitchat.tests.ws-redirect-probe")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        defer { listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil; listener.cancel() }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable (Result<UInt16, Error>) -> Void = { r in if done.withLock({ f in guard !f else { return false }; f = true; return true }) { continuation.resume(with: r) } }
            listener.stateUpdateHandler = { [weak listener] state in
                if case .ready = state, let bound = listener?.port?.rawValue { resumeOnce(.success(bound)) }
                else if case .failed(let error) = state { resumeOnce(.failure(error)) }
                else if case .cancelled = state { resumeOnce(.failure(CancellationError())) }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                let respond: @Sendable (String) -> Void = { text in
                    let response: Data
                    if text.hasPrefix("GET /target ") {
                        targetHits.withLock { $0 += 1 }
                        response = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    } else if text.hasPrefix("GET /relay "),
                              let keyLine = text.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }) {
                        let key = keyLine.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
                        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                        let hello = Data("hello".utf8)
                        response = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8) + Data([0x81, UInt8(hello.count)]) + hello
                    } else {
                        let spec = redirectSpec.withLock { $0 }
                        response = Data("HTTP/1.1 \(spec.status) Redirect\r\nLocation: \(spec.location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    }
                    conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { first, _, _, err in
                    guard err == nil, let first, !first.isEmpty else { conn.cancel(); return }
                    if first[first.startIndex] == 0x05 {
                        socksHits.withLock { $0 += 1 }
                        Self.runSOCKS5(on: conn, buffer: first) { tail in Self.readHTTPHeader(on: conn, buffer: tail, onReady: respond) }
                    } else {
                        Self.readHTTPHeader(on: conn, buffer: first, onReady: respond)
                    }
                }
            }
            listener.start(queue: queue)
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let startURL = try #require(URL(string: "ws://127.0.0.1:\(port)/start"))
        let target = "127.0.0.1:\(port)/target"
        redirectSpec.withLock { $0 = (302, "ws://\(target)") }

        let unpatched = session.webSocketTask(with: startURL)
        _ = try await awaitCallback { done in unpatched.sendPing(pongReceiveHandler: done); unpatched.resume() }
        unpatched.cancel(with: .goingAway, reason: nil)
        #expect(targetHits.withLock { $0 } == 1)

        func expectBlocked(_ conn: NostrRelayConnectionProtocol, _ label: String) async throws -> NSError {
            let err = try await awaitCallback { done in conn.sendPing(pongReceiveHandler: done); conn.resume() }
            conn.cancel(with: .goingAway, reason: nil)
            let nsErr = try #require(err as NSError?, "\(label)")
            #expect(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorBadServerResponse, "\(label)")
            return nsErr
        }

        let cases = [(301, "ws://\(target)"), (302, "ws://\(target)"), (302, "http://\(target)"), (302, "/target"), (303, "http://\(target)"), (307, "ws://\(target)"), (308, "http://\(target)")]
        let policy = NostrRelayBackoffPolicy.default
        targetHits.withLock { $0 = 0 }
        for (status, location) in cases {
            redirectSpec.withLock { $0 = (status, location) }
            let nsErr = try await expectBlocked(URLSessionWebSocketTaskAdapter(base: session.webSocketTask(with: startURL)), "\(status) -> \(location)")
            #expect(policy.isPermanentDisconnectError(nsErr, viaTor: false) && !policy.isPermanentDisconnectError(nsErr, viaTor: true))
        }

        redirectSpec.withLock { $0 = (302, "ws://\(target)") }
        let torManager = TorURLSession(socksHost: "127.0.0.1", socksPort: Int(port))
        defer { torManager.rebuild() }
        let socksURL = try #require(URL(string: "ws://example.invalid/start"))
        _ = try await expectBlocked(TorURLSessionAdapter(torURLSession: torManager, context: .nostrDM).webSocketTask(with: socksURL), "TorURLSessionAdapter (SOCKS5)")
        #expect(socksHits.withLock { $0 } == 1)
        torManager.setProxyMode(useTor: false)
        _ = try await expectBlocked(TorURLSessionAdapter(torURLSession: torManager, context: .nostrDM).webSocketTask(with: startURL), "TorURLSessionAdapter")

        let rotating = URLSession(configuration: .ephemeral)
        defer { rotating.invalidateAndCancel() }
        let preRotatedTask = rotating.webSocketTask(with: startURL)
        rotating.finishTasksAndInvalidate()
        _ = try await expectBlocked(URLSessionWebSocketTaskAdapter(base: preRotatedTask), "finishTasksAndInvalidate")
        #expect(targetHits.withLock { $0 } == 0)

        let normal = URLSessionWebSocketTaskAdapter(base: session.webSocketTask(with: try #require(URL(string: "ws://127.0.0.1:\(port)/relay"))))
        let received: Result<URLSessionWebSocketTask.Message, Error> = try await awaitCallback { done in normal.receive(completionHandler: done); normal.resume() }
        normal.cancel(with: .goingAway, reason: nil)
        if case .success(.string(let text)) = received { #expect(text == "hello") }
        else { Issue.record("Expected hello text frame, got \(received)") }
    }

    private func awaitCallback<T: Sendable>(timeout: TimeInterval = TestConstants.settleTimeout, _ start: (@escaping @Sendable (T) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let state = OSAllocatedUnfairLock<(done: Bool, timer: Task<Void, Never>?)>(initialState: (false, nil))
            let finish: @Sendable (Result<T, Error>) -> Void = { result in
                let (resume, timer) = state.withLock { s -> (Bool, Task<Void, Never>?) in
                    guard !s.done else { return (false, nil) }; s.done = true; defer { s.timer = nil }; return (true, s.timer)
                }
                guard resume else { return }
                timer?.cancel()
                continuation.resume(with: result)
            }
            let timer = Task { try? await Task.sleep(for: .seconds(timeout)); if !Task.isCancelled { finish(.failure(TestError.timeout)) } }
            if state.withLock({ s in if s.done { return true }; s.timer = timer; return false }) { timer.cancel() }
            start { finish(.success($0)) }
        }
    }

    private static func runSOCKS5(on conn: NWConnection, step: Int = 0, buffer: Data = Data(), onReady: @escaping @Sendable (Data) -> Void) {
        let b = Array(buffer)
        let reply: (Int, Data, Int) -> Void = { next, bytes, drop in
            let tail = Data(b.dropFirst(drop))
            conn.send(content: bytes, completion: .contentProcessed { err in
                guard err == nil else { conn.cancel(); return }
                if next == 3 { onReady(tail) } else { runSOCKS5(on: conn, step: next, buffer: tail, onReady: onReady) }
            })
        }
        if step == 0, b.count >= 2, b[0] == 0x05, b.count >= 2 + Int(b[1]) { reply(1, Data([0x05, 0x02]), 2 + Int(b[1])); return }
        if step == 1, b.count >= 2, b[0] == 0x01, b.count > 2 + Int(b[1]), b.count >= 3 + Int(b[1]) + Int(b[2 + Int(b[1])]) { reply(2, Data([0x01, 0x00]), 3 + Int(b[1]) + Int(b[2 + Int(b[1])])); return }
        if step == 2, b.count >= 5, b[0] == 0x05, b[1] == 0x01 {
            let len = b[3] == 0x01 ? 10 : (b[3] == 0x03 ? 7 + Int(b[4]) : (b[3] == 0x04 ? 22 : -1))
            guard len > 0 else { conn.cancel(); return }
            if b.count >= len { reply(3, Data([0x05, 0, 0, 1, 0, 0, 0, 0, 0, 0]), len); return }
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, _, err in
            guard err == nil, let chunk, !chunk.isEmpty else { conn.cancel(); return }
            runSOCKS5(on: conn, step: step, buffer: buffer + chunk, onReady: onReady)
        }
    }

    private static func readHTTPHeader(on conn: NWConnection, buffer: Data, onReady: @escaping @Sendable (String) -> Void) {
        if buffer.range(of: Data("\r\n\r\n".utf8)) != nil { onReady(String(data: buffer, encoding: .utf8) ?? ""); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, isComplete, error in
            guard error == nil else { conn.cancel(); return }
            let data = buffer + (chunk ?? Data())
            if data.range(of: Data("\r\n\r\n".utf8)) != nil { onReady(String(data: data, encoding: .utf8) ?? "") }
            else if isComplete { conn.cancel() }
            else { readHTTPHeader(on: conn, buffer: data, onReady: onReady) }
        }
    }
}
