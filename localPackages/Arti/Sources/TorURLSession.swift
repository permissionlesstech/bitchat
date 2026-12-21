import Foundation
import Network

/// Provides shared URLSessions that route traffic via Tor's SOCKS5 proxy
/// when Tor is enforced/ready, with RFC 1929 per-context stream isolation so
/// Nostr account DMs, per-geohash location channels, courier drops, relay
/// directories, public vs. encrypted Blossom media, Cashu mints, and Push
/// Gateway requests never share Tor circuits.
public final class TorURLSession: @unchecked Sendable {
    public enum IsolationContext: Hashable, Sendable {
        case defaultContext
        /// Legacy general Nostr context kept for backward compatibility.
        /// Prefer `.nostrDM`, `.nostrFeed`, `.nostrGeo`, or `.nostrCourier` for stream separation.
        case nostr
        case nostrDM
        /// Public reads keyed by author on the default relays: Home Feed
        /// follow notes and kind-0 profile lookups.
        case nostrFeed
        case nostrGeo(String)
        case nostrCourier
        case directory
        /// Legacy general Blossom context kept for backward compatibility.
        /// Prefer `.blossomPublicUpload`, `.blossomGeoUpload`, `.blossomPublicDownload`,
        /// `.blossomEncryptedUpload`, or `.blossomEncryptedDownload` for stream separation.
        case blossom
        /// Public uploads signed with the account identity (the public handle).
        case blossomPublicUpload
        /// Public uploads signed with the identity of one geohash cell. Each
        /// cell has its own circuit, so a server cannot link the identities of
        /// two cells by exit node.
        case blossomGeoUpload(String)
        case blossomPublicDownload
        /// Encrypted media of private chats: direct messages and private groups.
        case blossomEncryptedUpload
        case blossomEncryptedDownload
        case cashu
        case push

        // Static non-parameterized contexts.
        // periphery:ignore - public API on Tor package exercised by TorTests
        public static let allCases: [IsolationContext] = [
            .defaultContext,
            .nostr,
            .nostrDM,
            .nostrFeed,
            .nostrCourier,
            .directory,
            .blossom,
            .blossomPublicUpload,
            .blossomPublicDownload,
            .blossomEncryptedUpload,
            .blossomEncryptedDownload,
            .cashu,
            .push
        ]

        /// Canonical RFC 1929 SOCKS5 username isolating Tor circuits per context.
        public var rawValue: String {
            switch self {
            case .defaultContext:
                return "default"
            case .nostr:
                return "nostr"
            case .nostrDM:
                return "nostr-dm"
            case .nostrFeed:
                return "nostr-feed"
            case .nostrGeo(let geohash):
                let normalized = Self.normalizedGeohashToken(geohash)
                return normalized.isEmpty ? "nostr-geo" : "nostr-geo:\(normalized)"
            case .nostrCourier:
                return "nostr-courier"
            case .directory:
                return "directory"
            case .blossom:
                return "blossom"
            case .blossomPublicUpload:
                return "blossom-public-upload"
            case .blossomGeoUpload(let geohash):
                let normalized = Self.normalizedGeohashToken(geohash)
                return normalized.isEmpty ? "blossom-geo-upload" : "blossom-geo-upload:\(normalized)"
            case .blossomPublicDownload:
                return "blossom-public-download"
            case .blossomEncryptedUpload:
                return "blossom-encrypted-upload"
            case .blossomEncryptedDownload:
                return "blossom-encrypted-download"
            case .cashu:
                return "cashu"
            case .push:
                return "push"
            }
        }

        // periphery:ignore - public API on Tor package exercised by TorTests
        public var socksUsername: String { rawValue }

        public var isDynamicGeohash: Bool {
            switch self {
            case .nostrGeo, .blossomGeoUpload: return true
            default: return false
            }
        }

        public static func == (lhs: IsolationContext, rhs: IsolationContext) -> Bool {
            switch (lhs, rhs) {
            case (.defaultContext, .defaultContext),
                 (.nostr, .nostr),
                 (.nostrDM, .nostrDM),
                 (.nostrFeed, .nostrFeed),
                 (.nostrCourier, .nostrCourier),
                 (.directory, .directory),
                 (.blossom, .blossom),
                 (.blossomPublicUpload, .blossomPublicUpload),
                 (.blossomPublicDownload, .blossomPublicDownload),
                 (.blossomEncryptedUpload, .blossomEncryptedUpload),
                 (.blossomEncryptedDownload, .blossomEncryptedDownload),
                 (.cashu, .cashu),
                 (.push, .push):
                return true
            case (.nostrGeo(let a), .nostrGeo(let b)),
                 (.blossomGeoUpload(let a), .blossomGeoUpload(let b)):
                if a == b { return true }
                return normalizedGeohashToken(a) == normalizedGeohashToken(b)
            default:
                return false
            }
        }

        public func hash(into hasher: inout Hasher) {
            switch self {
            case .defaultContext: hasher.combine(0 as UInt8)
            case .nostr: hasher.combine(1 as UInt8)
            case .nostrDM: hasher.combine(2 as UInt8)
            case .nostrGeo(let geohash):
                hasher.combine(3 as UInt8)
                hasher.combine(Self.normalizedGeohashToken(geohash))
            case .nostrCourier: hasher.combine(4 as UInt8)
            case .directory: hasher.combine(5 as UInt8)
            case .blossom: hasher.combine(6 as UInt8)
            case .cashu: hasher.combine(7 as UInt8)
            case .push: hasher.combine(8 as UInt8)
            case .nostrFeed: hasher.combine(9 as UInt8)
            case .blossomPublicUpload: hasher.combine(10 as UInt8)
            case .blossomPublicDownload: hasher.combine(11 as UInt8)
            case .blossomEncryptedUpload: hasher.combine(12 as UInt8)
            case .blossomEncryptedDownload: hasher.combine(13 as UInt8)
            case .blossomGeoUpload(let geohash):
                hasher.combine(14 as UInt8)
                hasher.combine(Self.normalizedGeohashToken(geohash))
            }
        }

        /// Normalizes a geohash/cell token to lowercase ASCII within RFC 1929
        /// `ULEN` (`1..255` bytes) bounds.
        static func normalizedGeohashToken(_ raw: String) -> String {
            let utf8 = raw.utf8
            if !utf8.isEmpty && utf8.count <= 64 {
                var alreadyNormalizedASCII = true
                for b in utf8 {
                    // Reject ASCII whitespace/control (<= 0x20), uppercase A-Z (0x41..0x5A),
                    // or non-ASCII (>= 0x80) which may contain Unicode whitespace or case.
                    if b <= 0x20 || (b >= 0x41 && b <= 0x5A) || b >= 0x7F {
                        alreadyNormalizedASCII = false
                        break
                    }
                }
                if alreadyNormalizedASCII {
                    return raw
                }
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { return "" }
            if trimmed.utf8.count <= 64 {
                return trimmed
            }
            return String(trimmed.utf8.prefix(64)).flatMap { String($0) }
                ?? String(trimmed.prefix(64))
        }
    }

    public static let defaultMaxCachedGeoSessions = 8
    public static let shared = TorURLSession()

    private let socksHost: String
    private(set) var socksPort: UInt16
    private(set) var socksAuthSecret: String?
    private let maxCachedGeoSessions: Int

    public convenience init() {
        self.init(
            socksHost: TorProxyDefaults.host,
            socksPort: TorProxyDefaults.port,
            socksAuthSecret: nil,
            maxCachedGeoSessions: Self.defaultMaxCachedGeoSessions
        )
    }

    public init(
        socksHost: String,
        socksPort: Int,
        socksAuthSecret: String? = nil,
        maxCachedGeoSessions: Int = TorURLSession.defaultMaxCachedGeoSessions
    ) {
        self.socksHost = socksHost
        self.socksPort = UInt16(clamping: socksPort)
        self.socksAuthSecret = (socksAuthSecret?.isEmpty == false) ? socksAuthSecret : nil
        self.maxCachedGeoSessions = max(1, maxCachedGeoSessions)
    }

    private let lock = NSLock()

    // Lazily instantiated so an unused clearnet (or Tor) session is never
    // allocated until that mode is actually active.
    private var defaultSession: URLSession?
    private var torSessions: [IsolationContext: URLSession] = [:]
    // Bounded LRU of dynamic geohash sessions (`.nostrGeo`, `.blossomGeoUpload`)
    // so hopping across many geohashes cannot accumulate ephemeral URLSession
    // instances unboundedly.
    private var geoTorSessions: [IsolationContext: URLSession] = [:]
    private var geoLRUOrder: [IsolationContext] = []
    // Reference counts of dynamic geohash contexts with live WebSocket pools or
    // running uploads so the LRU cap evicts only idle sessions and never tears
    // down live work when >`maxCachedGeoSessions` geohashes are open.
    private var activeGeoContextCounts: [IsolationContext: Int] = [:]
    private var isolationEpochNonce: String = UUID().uuidString
    private var contextCircuitGenerations: [IsolationContext: UInt64] = [:]
    private var useTorProxy: Bool = true

    // periphery:ignore - public convenience accessor on Tor package
    public var session: URLSession {
        session(for: .defaultContext)
    }

    /// Current SOCKS5 isolation epoch nonce (rotated on every `rebuild()`).
    public var currentEpochNonce: String {
        lock.lock()
        defer { lock.unlock() }
        return isolationEpochNonce
    }

    /// Whether sessions are currently configured to route strictly through the local Tor SOCKS5 proxy.
    public var isUsingTorProxy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return useTorProxy
    }

    /// Updates the live Arti loopback SOCKS5 port and per-run authentication
    /// secret. When either changes, invalidates cached Tor sessions and rotates
    /// the isolation epoch so subsequent connections target the live endpoint.
    public func configureProxy(port: UInt16, authSecret: String?) {
        let normalizedSecret = (authSecret?.isEmpty == false) ? authSecret : nil
        var oldTorSessions: [URLSession] = []
        lock.lock()
        let changed = (socksPort != port) || (socksAuthSecret != normalizedSecret)
        if changed {
            socksPort = port
            socksAuthSecret = normalizedSecret
            oldTorSessions = Array(torSessions.values) + Array(geoTorSessions.values)
            torSessions.removeAll()
            geoTorSessions.removeAll()
            geoLRUOrder.removeAll()
            contextCircuitGenerations.removeAll()
            isolationEpochNonce = UUID().uuidString
        }
        lock.unlock()

        for oldTor in oldTorSessions {
            oldTor.invalidateAndCancel()
        }
    }

    /// Current SOCKS5 RFC 1929 password for `context`, combining the optional
    /// per-run authentication secret, session epoch nonce, and any per-context
    /// circuit rotation generation.
    public func currentPassword(for context: IsolationContext) -> String {
        lock.lock()
        defer { lock.unlock() }
        return socksPasswordLocked(for: context)
    }

    private func socksPasswordLocked(for context: IsolationContext) -> String {
        let isolationToken: String
        if let gen = contextCircuitGenerations[context], gen > 0 {
            isolationToken = "\(isolationEpochNonce)-\(gen)"
        } else {
            isolationToken = isolationEpochNonce
        }
        if let secret = socksAuthSecret, !secret.isEmpty {
            return "\(secret):\(isolationToken)"
        }
        return isolationToken
    }

    /// Number of dynamic geohash Tor sessions currently cached.
    public var cachedGeohashSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return geoTorSessions.count
    }

    /// Number of distinct dynamic geohash contexts currently marked active.
    public var activeGeohashContextCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeGeoContextCounts.count
    }

    /// Marks a dynamic geohash isolation context as actively holding live
    /// connections (refcounted) so LRU eviction never invalidates its `URLSession`
    /// while subscriptions, WebSockets, or uploads remain open. Call it before
    /// `session(for:)`.
    public func markContextActive(_ context: IsolationContext) {
        guard context.isDynamicGeohash else { return }
        lock.lock()
        activeGeoContextCounts[context, default: 0] += 1
        lock.unlock()
    }

    /// Releases one active-use hold on a dynamic geohash isolation context.
    /// If the cache exceeds `maxCachedGeoSessions`, oldest idle geohash
    /// sessions are evicted and invalidated immediately.
    public func markContextIdle(_ context: IsolationContext) {
        guard context.isDynamicGeohash else { return }
        var evictedSessions: [URLSession] = []
        defer {
            for evicted in evictedSessions {
                evicted.invalidateAndCancel()
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if let count = activeGeoContextCounts[context] {
            if count <= 1 {
                activeGeoContextCounts.removeValue(forKey: context)
            } else {
                activeGeoContextCounts[context] = count - 1
            }
        }
        evictIdleGeoSessionsLocked(preserving: nil, into: &evictedSessions)
    }

    private func sessionLocked(
        for context: IsolationContext,
        evictedSessions: inout [URLSession]
    ) -> URLSession {
        if useTorProxy {
            if context.isDynamicGeohash {
                if let existing = geoTorSessions[context] {
                    touchGeoLRULocked(context)
                    return existing
                }
                let created = Self.makeTorSession(
                    host: socksHost,
                    port: socksPort,
                    context: context,
                    epochNonce: socksPasswordLocked(for: context)
                )
                geoTorSessions[context] = created
                geoLRUOrder.append(context)
                evictIdleGeoSessionsLocked(preserving: context, into: &evictedSessions)
                return created
            }

            if let existing = torSessions[context] { return existing }
            let created = Self.makeTorSession(
                host: socksHost,
                port: socksPort,
                context: context,
                epochNonce: socksPasswordLocked(for: context)
            )
            torSessions[context] = created
            return created
        } else {
            if let existing = defaultSession { return existing }
            let created = Self.makeDefaultSession()
            defaultSession = created
            return created
        }
    }

    public func session(for context: IsolationContext) -> URLSession {
        var evictedSessions: [URLSession] = []
        defer {
            for evicted in evictedSessions {
                evicted.invalidateAndCancel()
            }
        }

        lock.lock()
        defer { lock.unlock() }
        return sessionLocked(for: context, evictedSessions: &evictedSessions)
    }

    /// Atomically looks up (or creates) the `URLSession` for `context`, creates a
    /// `URLSessionDataTask`, and attaches `delegate` while holding `lock`.
    ///
    /// Performing lookup, task creation, and delegate assignment under `lock`
    /// prevents concurrent `rebuild()`, `rotateSession(for:)`, and eviction calls
    /// from invalidating the session beforehand (which raises CFNetwork's
    /// `NSGenericException`) or cancelling a suspended task before its delegate
    /// is attached (which would drop `didCompleteWithError`).
    public func dataTask(
        for context: IsolationContext,
        with request: URLRequest,
        delegate: URLSessionTaskDelegate? = nil
    ) -> URLSessionDataTask {
        var evictedSessions: [URLSession] = []
        defer {
            for evicted in evictedSessions {
                evicted.invalidateAndCancel()
            }
        }

        lock.lock()
        defer { lock.unlock() }
        let session = sessionLocked(for: context, evictedSessions: &evictedSessions)
        let task = session.dataTask(with: request)
        task.delegate = delegate
        return task
    }

    /// Fail-closed variant of `dataTask(for:with:delegate:)` that atomically
    /// checks `useTorProxy == true` under `lock` before creating the task,
    /// returning `nil` when direct/clearnet mode is active.
    public func torOnlyDataTask(
        for context: IsolationContext,
        with request: URLRequest,
        delegate: URLSessionTaskDelegate? = nil
    ) -> URLSessionDataTask? {
        var evictedSessions: [URLSession] = []
        defer {
            for evicted in evictedSessions {
                evicted.invalidateAndCancel()
            }
        }

        lock.lock()
        defer { lock.unlock() }
        guard useTorProxy else { return nil }
        let session = sessionLocked(for: context, evictedSessions: &evictedSessions)
        let task = session.dataTask(with: request)
        task.delegate = delegate
        return task
    }

    /// Atomically looks up (or creates) the `URLSession` for `context` and creates
    /// a `URLSessionWebSocketTask` while holding `lock`, eliminating the
    /// invalidation race against concurrent `rebuild()`, `rotateSession(for:)`,
    /// and eviction calls.
    public func webSocketTask(
        for context: IsolationContext,
        with url: URL
    ) -> URLSessionWebSocketTask {
        var evictedSessions: [URLSession] = []
        defer {
            for evicted in evictedSessions {
                evicted.invalidateAndCancel()
            }
        }

        lock.lock()
        defer { lock.unlock() }
        let session = sessionLocked(for: context, evictedSessions: &evictedSessions)
        return session.webSocketTask(with: url)
    }

    /// Rotates the SOCKS5 circuit isolation credential for `context` so the
    /// next connection gets a fresh Tor circuit/exit node in Arti without
    /// abruptly cancelling any already-running tasks on the previous session.
    public func rotateSession(for context: IsolationContext) {
        let retired: URLSession? = {
            lock.lock()
            defer { lock.unlock() }
            let next = (contextCircuitGenerations[context] ?? 0) &+ 1
            contextCircuitGenerations[context] = next == 0 ? 1 : next
            guard useTorProxy else { return nil }
            if context.isDynamicGeohash {
                geoLRUOrder.removeAll { $0 == context }
                return geoTorSessions.removeValue(forKey: context)
            }
            return torSessions.removeValue(forKey: context)
        }()
        retired?.finishTasksAndInvalidate()
    }

    /// Evicts and invalidates the cached session for a specific isolation context
    /// (for example, when tearing down an inactive `.nostrGeo` channel).
    public func evictSession(for context: IsolationContext) {
        let evicted: URLSession? = {
            lock.lock()
            defer { lock.unlock() }
            if context.isDynamicGeohash {
                geoLRUOrder.removeAll { $0 == context }
                return geoTorSessions.removeValue(forKey: context)
            }
            return torSessions.removeValue(forKey: context)
        }()
        evicted?.invalidateAndCancel()
    }

    // Evicts all cached geohash sessions except those in `retainedGeohashes`.
    // periphery:ignore - public API on Tor package exercised by TorTests
    public func evictGeohashSessions(keeping retainedGeohashes: Set<String> = []) {
        let retainedContexts = Set(retainedGeohashes.flatMap { geohash -> [IsolationContext] in
            [.nostrGeo(geohash), .blossomGeoUpload(geohash)]
        })
        let evicted: [URLSession] = {
            lock.lock()
            defer { lock.unlock() }
            var toInvalidate: [URLSession] = []
            for key in Array(geoTorSessions.keys) where !retainedContexts.contains(key) {
                if let session = geoTorSessions.removeValue(forKey: key) {
                    toInvalidate.append(session)
                }
            }
            geoLRUOrder.removeAll { !retainedContexts.contains($0) }
            return toInvalidate
        }()
        for session in evicted {
            session.invalidateAndCancel()
        }
    }

    // Invalidate and cancel existing sessions and rotate the SOCKS5 isolation
    // epoch nonce so new clients bind cleanly to fresh Tor circuits (and drop
    // in-flight SOCKS sockets immediately) after a Tor restart, proxy mode
    // transition, or panic wipe. `activeGeoContextCounts` is intentionally
    // preserved here because active refcount leases are owned by live callers
    // (e.g. `NostrRelayManager`) and must continue protecting recreated
    // `.nostrGeo` sessions beyond `maxCachedGeoSessions` across Tor restarts.
    public func rebuild() {
        lock.lock()
        let oldDefault = defaultSession
        let oldTorSessions = Array(torSessions.values) + Array(geoTorSessions.values)
        defaultSession = nil
        torSessions.removeAll()
        geoTorSessions.removeAll()
        geoLRUOrder.removeAll()
        contextCircuitGenerations.removeAll()
        isolationEpochNonce = UUID().uuidString
        lock.unlock()

        oldDefault?.invalidateAndCancel()
        for oldTor in oldTorSessions {
            oldTor.invalidateAndCancel()
        }
    }

    public func setProxyMode(useTor: Bool) {
        lock.lock()
        guard useTorProxy != useTor else {
            lock.unlock()
            return
        }
        useTorProxy = useTor
        lock.unlock()
        rebuild()
    }

    private func touchGeoLRULocked(_ context: IsolationContext) {
        if let idx = geoLRUOrder.firstIndex(of: context) {
            if idx == geoLRUOrder.count - 1 { return }
            geoLRUOrder.remove(at: idx)
        }
        geoLRUOrder.append(context)
    }

    private func evictIdleGeoSessionsLocked(
        preserving protectedContext: IsolationContext?,
        into evictedSessions: inout [URLSession]
    ) {
        var scanIndex = 0
        while geoLRUOrder.count > maxCachedGeoSessions && scanIndex < geoLRUOrder.count {
            let candidate = geoLRUOrder[scanIndex]
            if candidate == protectedContext || (activeGeoContextCounts[candidate] ?? 0) > 0 {
                scanIndex += 1
                continue
            }
            geoLRUOrder.remove(at: scanIndex)
            if let evicted = geoTorSessions.removeValue(forKey: candidate) {
                evictedSessions.append(evicted)
            }
        }
    }

    private static let normalizedHTTPHeaders: [String: String] = [
        "User-Agent": "bitchat",
        "Accept-Language": "en-US,en;q=0.9"
    ]

    private static func makeEphemeralConfiguration(
        waitsForConnectivity: Bool
    ) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = waitsForConnectivity
        cfg.urlCache = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        // Pin fixed User-Agent and Accept-Language headers so CFNetwork does not
        // emit app build, Darwin kernel, or OS locale fingerprints across circuits.
        cfg.httpAdditionalHeaders = normalizedHTTPHeaders
        return cfg
    }

    private static func makeTorSession(
        host: String,
        port: UInt16,
        context: IsolationContext,
        epochNonce: String
    ) -> URLSession {
        // Tor sessions talk exclusively to the local loopback Arti SOCKS5 proxy;
        // `waitsForConnectivity = true` can park WebSocket tasks silently after a
        // SOCKS5 refusal (status 5) instead of failing fast so callers can rotate
        // circuits and retry with backoff.
        let cfg = makeEphemeralConfiguration(waitsForConnectivity: false)
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: UInt16(TorProxyDefaults.port))
        )
        var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
        proxy.applyCredential(username: context.rawValue, password: epochNonce)
        proxy.allowFailover = false
        cfg.proxyConfigurations = [proxy]
        return URLSession(configuration: cfg)
    }

    private static func makeDefaultSession() -> URLSession {
        URLSession(configuration: makeEphemeralConfiguration(waitsForConnectivity: true))
    }
}
