import BitLogger
import Combine
import Foundation
import os
import Tor

protocol NostrRelayConnectionProtocol: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)
    /// Invokes `pongReceiveHandler` at most once on an arbitrary queue; may
    /// invoke it zero times on cancellation, session invalidation, or a
    /// blackholed stream, so callers must bound waits with their own timeout.
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
}

protocol NostrRelaySessionProtocol {
    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol
}

final class URLSessionWebSocketTaskAdapter: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let base: URLSessionWebSocketTask

    init(base: URLSessionWebSocketTask) {
        self.base = base
        // Refuse all HTTP redirects during the WebSocket upgrade handshake so a
        // relay or Tor exit node cannot steer the connection off the validated
        // NostrRelayURL target (e.g. to cleartext, loopback, or another host).
        base.delegate = WebSocketRedirectBlocker.shared
    }

    func resume() {
        base.resume()
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        base.cancel(with: closeCode, reason: reason)
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        base.send(message, completionHandler: completionHandler)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        base.receive(completionHandler: completionHandler)
    }

    private enum PingCallbackState {
        case pending
        case completed(hadError: Bool)
    }

    /// Wraps `pongReceiveHandler` in a one-shot lock so duplicate CFNetwork
    /// callbacks (e.g. concurrent pong and socket teardown/cancellation) invoke
    /// the downstream handler at most once, logging if a non-nil teardown error
    /// arrives after an initial pong.
    static func makeOneShotPingHandler(
        _ pongReceiveHandler: @escaping @Sendable (Error?) -> Void
    ) -> @Sendable (Error?) -> Void {
        let state = OSAllocatedUnfairLock(initialState: PingCallbackState.pending)
        return { error in
            let previous = state.withLock { current -> PingCallbackState in
                let prior = current
                if case .pending = current {
                    current = .completed(hadError: error != nil)
                }
                return prior
            }
            switch previous {
            case .pending:
                pongReceiveHandler(error)
            case .completed(let hadError):
                if !hadError, let error {
                    SecureLogger.debug(
                        "Ignored trailing WebSocket ping error after pong (code=\((error as NSError).code))",
                        category: .nostr
                    )
                }
            }
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        base.sendPing(pongReceiveHandler: Self.makeOneShotPingHandler(pongReceiveHandler))
    }
}

private final class WebSocketRedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = WebSocketRedirectBlocker()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        _ = session
        _ = task
        _ = request
        SecureLogger.warning(
            "Blocked HTTP redirect (status=\(response.statusCode)) on Nostr relay WebSocket",
            category: .nostr
        )
        completionHandler(nil)
    }
}

struct TorURLSessionAdapter: NostrRelaySessionProtocol {
    let torURLSession: TorURLSession
    let context: TorURLSession.IsolationContext

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        let task = torURLSession.webSocketTask(for: context, with: url)
        // Byte bound per inbound frame; without it the per-relay buffer cap
        // (nostrInboundPerRelayBufferCap) bounds FRAMES but not BYTES, and a
        // hostile relay could pile up cap × 1 MiB (URLSession default) per
        // connection. See TransportConfig.nostrInboundMaxFrameBytes for the
        // sizing rationale. Oversized frames fail the receive with an error.
        task.maximumMessageSize = TransportConfig.nostrInboundMaxFrameBytes
        return URLSessionWebSocketTaskAdapter(base: task)
    }
}

struct NostrRelayManagerDependencies {
    var activationAllowed: () -> Bool
    var userTorEnabled: () -> Bool
    var hasMutualFavorites: () -> Bool
    var hasLocationPermission: () -> Bool
    var mutualFavoritesPublisher: AnyPublisher<Set<Data>, Never>
    var locationPermissionPublisher: AnyPublisher<LocationChannelManager.PermissionState, Never>
    var torEnforced: () -> Bool
    var torIsReady: () -> Bool
    var torIsForeground: () -> Bool
    var awaitTorReady: (@escaping @MainActor @Sendable (Bool) -> Void) -> Void
    var makeSession: () -> NostrRelaySessionProtocol
    var scheduleAfter: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    var now: () -> Date
    /// Uniform random value in [0, 1) used to jitter reconnect backoff.
    /// Injectable so tests can pin or sweep the jitter deterministically.
    var jitterUnit: () -> Double
    /// Where relay-settings changes are observed. Injectable so a test can use
    /// its own center instead of racing the process-wide one.
    var notificationCenter: NotificationCenter = .default
    /// Relays added by hand, merged with the built-in set. Injectable so tests
    /// do not have to write to shared preferences.
    var customRelays: () -> [String] = { NostrRelaySettings.customRelays() }
    /// Whether a location channel is currently open. Mirrors the third arm of
    /// `NetworkActivationService`'s gate: teleporting into a geohash needs no
    /// location permission, and without this the relays would stay filtered out
    /// for someone who denied location and has no mutual favorites.
    var isInLocationChannel: () -> Bool = { false }
    var selectedChannelPublisher: AnyPublisher<ChannelID, Never> = Empty().eraseToAnyPublisher()
    /// Whether the user belongs to any multi-member hybrid group. Allows
    /// default DM relays to connect and carry sealed group envelopes even when
    /// the user has no 1:1 mutual favorites and no location permission.
    var hasNostrGroups: () -> Bool = { false }
    var hasNostrGroupsPublisher: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher()
    /// Whether the user follows Nostr authors or opted into a persistent
    /// Public Handle. Allows default relays to connect for Home Feed and
    /// profile lookups without requiring location permission or mutual DMs.
    var hasFollowedAuthors: () -> Bool = { false }
    var hasFollowedAuthorsPublisher: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher()
    /// Per-context session factory isolating `.nostrDM`, `.nostrGeo(geohash)`,
    /// and `.nostrCourier` onto separate SOCKS5 circuits and WebSocket pools.
    /// Falls back to `makeSession()` when nil (existing unit-test harnesses).
    var makeSessionForContext: ((TorURLSession.IsolationContext) -> NostrRelaySessionProtocol)? = nil
    /// Evicts a cached session when a dynamic isolation context (e.g. a departed
    /// `.nostrGeo` channel) tears down all its sockets.
    var evictSessionForContext: ((TorURLSession.IsolationContext) -> Void)? = nil
    /// Marks a dynamic isolation context (e.g. `.nostrGeo`) as actively holding
    /// live sockets so the `TorURLSession` LRU cap never invalidates an in-use session.
    var markSessionContextActive: (@Sendable (TorURLSession.IsolationContext) -> Void)? = nil
    /// Releases the active hold when a dynamic isolation context no longer owns
    /// any live sockets.
    var markSessionContextIdle: (@Sendable (TorURLSession.IsolationContext) -> Void)? = nil
    /// Rotates the SOCKS5 isolation credential for a context so retry attempts
    /// build a fresh Tor circuit instead of reusing a dead/blocked exit node.
    var rotateSessionForContext: ((TorURLSession.IsolationContext) -> Void)? = nil
    /// Ensures Tor has started (or wakes a dormant instance) when a foreground
    /// DM send finds Tor unready while network activation is allowed.
    var ensureTorRunning: (() -> Void)? = nil
    /// Restarts Arti when all standing DM relays fail across consecutive
    /// rotated Tor circuits while Tor still reports ready (blackholed guard).
    var restartTorForStalledCircuits: (() -> Void)? = nil
}

extension NostrRelayManagerDependencies {
    @MainActor
    static func live() -> Self {
        Self(
            activationAllowed: { NetworkActivationService.shared.activationAllowed },
            userTorEnabled: { NetworkActivationService.shared.userTorEnabled },
            hasMutualFavorites: { !FavoritesPersistenceService.shared.mutualFavorites.isEmpty },
            hasLocationPermission: { LocationChannelManager.shared.permissionState == .authorized },
            mutualFavoritesPublisher: ObservationToken.publisher { FavoritesPersistenceService.shared.mutualFavorites },
            locationPermissionPublisher: ObservationToken.publisher { LocationChannelManager.shared.permissionState },
            torEnforced: { TorManager.shared.torEnforced },
            torIsReady: { TorManager.shared.isReady },
            torIsForeground: { TorManager.shared.isForeground() },
            awaitTorReady: { completion in
                Task { @MainActor in
                    let ready = await TorManager.shared.awaitReady()
                    completion(ready)
                }
            },
            makeSession: { TorURLSessionAdapter(torURLSession: .shared, context: .nostrDM) },
            scheduleAfter: { delay, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
            },
            now: Date.init,
            jitterUnit: { Double.random(in: 0..<1) },
            isInLocationChannel: {
                if case .location = LocationChannelManager.shared.selectedChannel { return true }
                return false
            },
            selectedChannelPublisher: ObservationToken.publisher { LocationChannelManager.shared.selectedChannel },
            hasNostrGroups: { NetworkActivationService.shared.hasNostrGroups },
            hasNostrGroupsPublisher: ObservationToken.publisher { NetworkActivationService.shared.hasNostrGroups },
            hasFollowedAuthors: {
                !NostrFollowsStore.shared.allFollowedPubkeys.isEmpty
                    || NostrProfileStore.shared.isPublicHandleEnabled
            },
            hasFollowedAuthorsPublisher: Publishers.Merge(
                NotificationCenter.default.publisher(for: NostrFollowsStore.didChangeNotification)
                    .receive(on: DispatchQueue.main)
                    .compactMap { note -> Bool? in
                        MainActor.assumeIsolated {
                            guard note.object as AnyObject? === NostrFollowsStore.shared else { return nil }
                            return !NostrFollowsStore.shared.allFollowedPubkeys.isEmpty
                                || NostrProfileStore.shared.isPublicHandleEnabled
                        }
                    },
                NotificationCenter.default.publisher(for: NostrProfileStore.didChangeNotification)
                    .receive(on: DispatchQueue.main)
                    .compactMap { note -> Bool? in
                        MainActor.assumeIsolated {
                            guard note.object as AnyObject? === NostrProfileStore.shared else { return nil }
                            return !NostrFollowsStore.shared.allFollowedPubkeys.isEmpty
                                || NostrProfileStore.shared.isPublicHandleEnabled
                        }
                    }
            ).eraseToAnyPublisher(),
            makeSessionForContext: { context in
                TorURLSessionAdapter(torURLSession: .shared, context: context)
            },
            evictSessionForContext: { context in
                TorURLSession.shared.evictSession(for: context)
            },
            markSessionContextActive: { context in
                TorURLSession.shared.markContextActive(context)
            },
            markSessionContextIdle: { context in
                TorURLSession.shared.markContextIdle(context)
            },
            rotateSessionForContext: { context in
                TorURLSession.shared.rotateSession(for: context)
            },
            ensureTorRunning: {
                TorManager.shared.startIfNeeded()
            },
            restartTorForStalledCircuits: {
                TorManager.shared.ensureRunningOnForeground(forceRestart: true)
            }
        )
    }
}
