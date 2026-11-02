//
// NostrRelayLiveAuthProbe.swift
// bitchatTests
//
// Opt-in live NIP-42 probe. Port of the Android
// NostrLiveRelayAuthContract / NostrRelayLiveAuthProbe
// (bitchat-android #987). NOT part of the offline suite: the test is
// skipped unless a relay is explicitly provided via the
// BITCHAT_NOSTR_LIVE_RELAY environment variable. Run it only when live
// access to the selected relay has been authorized:
//
//   BITCHAT_NOSTR_LIVE_RELAY='wss://<relay-from-csv>' \
//     swift test --filter NostrRelayLiveAuthProbe
//
// The probe uses the production relay manager with a derived identity for
// a clearly synthetic channel in disposable (in-memory) test storage,
// requires the chosen secure relay to appear in the repo's bundled CSV,
// and verifies `auth-required`, a matching accepted proof, and `EOSE` on
// the retried subscription. It publishes no messages (an outbound EVENT
// fails the probe) and reads no user storage or location data.
//

import BitFoundation
import Combine
import Foundation
import XCTest
@testable import bitchat

@MainActor
final class NostrRelayLiveAuthProbe: XCTestCase {

    /// This sentinel is deliberately not a geohash and cannot encode a
    /// user's location (Android: "synthetic-live-channel").
    private static let syntheticChannel = "synthetic-live-channel"
    /// `fileprivate`: also read by the file-scope `LiveProbeResults`.
    fileprivate static let subscriptionID = "synthetic-nip42-probe"

    func testCsvRelayRequiresNIP42AndServesTheRealRelayManagerAfterAuthentication() async throws {
        guard let relayURL = ProcessInfo.processInfo.environment["BITCHAT_NOSTR_LIVE_RELAY"] else {
            throw XCTSkip(
                "Live relay probe is opt-in; pass BITCHAT_NOSTR_LIVE_RELAY='wss://<relay-from-csv>'"
            )
        }
        guard relayURL.hasPrefix("wss://") else {
            throw XCTSkip("A secure relay URL is required")
        }

        // The chosen relay must appear in the app's bundled CSV
        // (Android: the assets CSV; here the repository's reviewed copy,
        // the same trust path GeoRelayDirectory uses for local loads).
        let csvHosts = try Self.bundledCSVHosts()
        let relayHost = String(relayURL.dropFirst("wss://".count)).trimmingCharacters(in: ["/"])
        guard csvHosts.contains(relayHost) else {
            throw XCTSkip("Relay must be in the app CSV")
        }

        // Synthetic channel identity in disposable in-memory storage, plus
        // the reload proof: a cold bridge over the same storage must
        // rederive the same key (Android: clearGeohashIdentityCache +
        // re-derive from encrypted storage).
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let identity = try bridge.deriveIdentity(forGeohash: Self.syntheticChannel)
        let restored = try NostrIdentityBridge(keychain: keychain)
            .deriveIdentity(forGeohash: Self.syntheticChannel)
        guard identity.publicKeyHex == restored.publicKeyHex else {
            XCTFail("Synthetic channel identity must survive reloading secure storage")
            return
        }

        let results = LiveProbeResults(identity: identity)
        let normalizedObservedURL = NostrRelayURL.normalized(relayURL) ?? relayURL

        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(.authorized)
        let manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { false },
                hasMutualFavorites: { false },
                hasLocationPermission: { permissionSubject.value == .authorized },
                mutualFavoritesPublisher: CurrentValueSubject<Set<Data>, Never>([]).eraseToAnyPublisher(),
                locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
                torEnforced: { false },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { _ in },
                makeSession: { ObservedRelaySession(results: results, normalizedObservedURL: normalizedObservedURL) },
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                now: Date.init,
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [relayURL] },
                isInLocationChannel: { true }
            )
        )

        // No channel/location tags, user data, historical queries, or
        // EVENT publication: a one-event gift-wrap mailbox for the channel
        // key only.
        var filter = NostrFilter.giftWrapsFor(pubkey: identity.publicKeyHex, since: Date())
        filter.limit = 1
        manager.subscribe(
            filter: filter,
            id: Self.subscriptionID,
            relayUrls: [relayURL],
            handler: { _ in },
            authenticationIdentity: { identity }
        )

        let completed = await TestHelpers.waitUntil(
            { results.completed },
            timeout: 40,
            pollInterval: 0.05
        )
        let summary = results.summary

        XCTAssertTrue(completed, summary)
        XCTAssertTrue(results.challenge, summary)
        XCTAssertTrue(results.authRequired, summary)
        XCTAssertTrue(results.proofAccepted, summary)
        XCTAssertGreaterThanOrEqual(results.requests, 2, summary)
        XCTAssertTrue(results.eose, summary)
        XCTAssertFalse(results.failed, summary)
        XCTAssertFalse(results.invalidProof, summary)
        XCTAssertFalse(results.publishedEvent, summary)

        // Android: the probe's manager disconnects in `finally`, i.e. after
        // the assertions — a post-cancel receive failure must not race the
        // `failed` flag.
        manager.disconnect()
    }

    /// Hosts of the repo's bundled relay CSV
    /// (Android: `nostr_relays.csv` assets lines, host column,
    /// `wss://`-stripped, trailing slash trimmed).
    private static func bundledCSVHosts() throws -> Set<String> {
        let url = URL(fileURLWithPath: "relays/online_relays_gps.csv")
        let csv = try String(contentsOf: url, encoding: .utf8)
        return Set(
            csv.split(separator: "\n")
                .dropFirst()
                .map { $0.prefix(while: { $0 != "," }).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        )
    }
}

// MARK: - Observed results

/// Thread-safe live-probe assertions (Android: the ObservedConnection's
/// atomic flags + CountDownLatch). `receive` records from the socket's
/// delegate queue; `send` records from the main actor.
private final class LiveProbeResults: @unchecked Sendable {
    let identity: NostrIdentity
    private let lock = NSLock()
    private var _challenge = false
    private var _authRequired = false
    private var _proofAccepted = false
    private var _requests = 0
    private var _eose = false
    private var _failed = false
    private var _invalidProof = false
    private var _publishedEvent = false
    private var _completed = false
    private var _proofID: String?

    init(identity: NostrIdentity) {
        self.identity = identity
    }

    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return "challenge=\(_challenge), authRequired=\(_authRequired), "
            + "proofAccepted=\(_proofAccepted), requests=\(_requests), "
            + "eose=\(_eose), failed=\(_failed), invalidProof=\(_invalidProof), "
            + "publishedEvent=\(_publishedEvent)"
    }

    var completed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _completed
    }

    var challenge: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _challenge
    }

    var authRequired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _authRequired
    }

    var proofAccepted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _proofAccepted
    }

    var requests: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var eose: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _eose
    }

    var failed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _failed
    }

    var invalidProof: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _invalidProof
    }

    var publishedEvent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _publishedEvent
    }

    // MARK: - Outbound (client -> relay)

    func recordOutbound(text: String) {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let type = frame.first as? String else { return }
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case "REQ":
            _requests += 1
        case "EVENT":
            _publishedEvent = true
        case "AUTH":
            if frame.count >= 2,
               let eventJSON = frame[1] as? [String: Any],
               let proof = try? NostrEvent(from: eventJSON) {
                _proofID = proof.id
                _invalidProof = _invalidProof ||
                    proof.pubkey != identity.publicKeyHex ||
                    !proof.isValidSignature()
            }
        default:
            break
        }
    }

    // MARK: - Inbound (relay -> client)

    func recordInbound(text: String) {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let type = frame.first as? String else { return }
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case "AUTH":
            _challenge = true
        case "CLOSED":
            if frame.count >= 3,
               frame[1] as? String == NostrRelayLiveAuthProbe.subscriptionID,
               let message = frame[2] as? String,
               message.hasPrefix("auth-required:") {
                _authRequired = true
            }
        case "OK":
            if frame.count >= 3,
               frame[1] as? String == _proofID,
               // A JSON boolean only (a JSON string/number must not be
               // accepted as a successful response).
               let success = frame[2] as? NSNumber,
               CFGetTypeID(success as CFTypeRef) == CFBooleanGetTypeID(),
               success.boolValue {
                _proofAccepted = true
            }
        case "EOSE":
            if frame.count >= 2,
               frame[1] as? String == NostrRelayLiveAuthProbe.subscriptionID,
               _proofAccepted {
                _eose = true
                _completed = true
            }
        default:
            break
        }
    }

    func recordFailure() {
        lock.lock()
        _failed = true
        lock.unlock()
    }
}

// MARK: - Observed session (Android: ObservedConnection / WebSocket.Factory)

/// A `NostrRelaySessionProtocol` whose tasks wrap the real
/// `URLSessionWebSocketTask` and observe every frame in both directions
/// (Android: the OkHttpClient + delegating WebSocket). Direct, non-Tor
/// transport, like the Android probe's plain client.
private struct ObservedRelaySession: NostrRelaySessionProtocol {
    let results: LiveProbeResults
    let normalizedObservedURL: String

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        let task = URLSession.shared.webSocketTask(with: url)
        // Same inbound frame byte bound as the production adapter.
        task.maximumMessageSize = TransportConfig.nostrInboundMaxFrameBytes
        let normalized = NostrRelayURL.normalized(url.absoluteString) ?? url.absoluteString
        return ObservedRelayConnection(
            base: task,
            results: normalized == normalizedObservedURL ? results : nil
        )
    }
}

private final class ObservedRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let base: URLSessionWebSocketTask
    private let results: LiveProbeResults?

    init(base: URLSessionWebSocketTask, results: LiveProbeResults?) {
        self.base = base
        self.results = results
    }

    func resume() {
        base.resume()
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        base.cancel(with: closeCode, reason: reason)
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            results?.recordOutbound(text: text)
        }
        base.send(message, completionHandler: completionHandler)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        base.receive { [results] result in
            if case .success(.string(let text)) = result {
                results?.recordInbound(text: text)
            }
            if case .failure = result {
                results?.recordFailure()
            }
            completionHandler(result)
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        base.sendPing { [results] error in
            if error != nil {
                results?.recordFailure()
            }
            pongReceiveHandler(error)
        }
    }
}
