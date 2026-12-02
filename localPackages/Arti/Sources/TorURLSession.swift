import Foundation
import Network

/// Provides shared URLSessions that route traffic via Tor's SOCKS5 proxy
/// when Tor is enforced/ready, with RFC 1929 per-context stream isolation so
/// Nostr account DMs, per-geohash location channels, courier drops, relay
/// directories, Blossom media, Cashu mints, and Push Gateway requests never
/// share Tor circuits.
public final class TorURLSession: @unchecked Sendable {
    public enum IsolationContext: Hashable, Sendable {
        case defaultContext
        /// Legacy general Nostr context kept for backward compatibility.
        /// Prefer `.nostrDM`, `.nostrGeo`, or `.nostrCourier` for stream separation.
        case nostr
        case nostrDM
        case nostrGeo(String)
        case nostrCourier
        case directory
        case blossom
        case cashu
        case push

        /// Static non-parameterized contexts.
        public static let allCases: [IsolationContext] = [
            .defaultContext,
            .nostr,
            .nostrDM,
            .nostrCourier,
            .directory,
            .blossom,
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
            case .nostrGeo(let geohash):
                let normalized = Self.normalizedGeohashToken(geohash)
                return normalized.isEmpty ? "nostr-geo" : "nostr-geo:\(normalized)"
            case .nostrCourier:
                return "nostr-courier"
            case .directory:
                return "directory"
            case .blossom:
                return "blossom"
            case .cashu:
                return "cashu"
            case .push:
                return "push"
            }
        }

        public var socksUsername: String { rawValue }

        public var isDynamicGeohash: Bool {
            if case .nostrGeo = self { return true }
            return false
        }

        public static func == (lhs: IsolationContext, rhs: IsolationContext) -> Bool {
            lhs.rawValue == rhs.rawValue
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(rawValue)
        }

        /// Normalizes a geohash/cell token to lowercase ASCII within RFC 1929
        /// `ULEN` (`1..255` bytes) bounds.
        static func normalizedGeohashToken(_ raw: String) -> String {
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
    private let socksPort: UInt16
    private let maxCachedGeoSessions: Int

    public convenience init() {
        self.init(
            socksHost: TorProxyDefaults.host,
            socksPort: TorProxyDefaults.port,
            maxCachedGeoSessions: Self.defaultMaxCachedGeoSessions
        )
    }

    public init(
        socksHost: String,
        socksPort: Int,
        maxCachedGeoSessions: Int = TorURLSession.defaultMaxCachedGeoSessions
    ) {
        self.socksHost = socksHost
        self.socksPort = UInt16(clamping: socksPort)
        self.maxCachedGeoSessions = max(1, maxCachedGeoSessions)
    }

    private let lock = NSLock()

    // Lazily instantiated so an unused clearnet (or Tor) session is never
    // allocated until that mode is actually active.
    private var defaultSession: URLSession?
    private var torSessions: [IsolationContext: URLSession] = [:]
    // Bounded LRU of dynamic `.nostrGeo` sessions so hopping across many
    // geohashes cannot accumulate ephemeral URLSession instances unboundedly.
    private var geoTorSessions: [IsolationContext: URLSession] = [:]
    private var geoLRUOrder: [IsolationContext] = []
    private var isolationEpochNonce: String = UUID().uuidString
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

    /// Number of dynamic `.nostrGeo` Tor sessions currently cached.
    public var cachedGeohashSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return geoTorSessions.count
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
                    epochNonce: isolationEpochNonce
                )
                geoTorSessions[context] = created
                geoLRUOrder.append(context)
                while geoLRUOrder.count > maxCachedGeoSessions {
                    let oldest = geoLRUOrder.removeFirst()
                    if let evicted = geoTorSessions.removeValue(forKey: oldest) {
                        evictedSessions.append(evicted)
                    }
                }
                return created
            }

            if let existing = torSessions[context] { return existing }
            let created = Self.makeTorSession(
                host: socksHost,
                port: socksPort,
                context: context,
                epochNonce: isolationEpochNonce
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

    /// Evicts all cached `.nostrGeo` sessions except those in `retainedGeohashes`.
    public func evictGeohashSessions(keeping retainedGeohashes: Set<String> = []) {
        let retainedContexts = Set(retainedGeohashes.map { IsolationContext.nostrGeo($0) })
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

    // Invalidate existing sessions and rotate the SOCKS5 isolation epoch nonce so
    // new clients bind cleanly to fresh Tor circuits after a Tor restart, proxy
    // mode transition, or panic wipe.
    public func rebuild() {
        lock.lock()
        let oldDefault = defaultSession
        let oldTorSessions = Array(torSessions.values) + Array(geoTorSessions.values)
        defaultSession = nil
        torSessions.removeAll()
        geoTorSessions.removeAll()
        geoLRUOrder.removeAll()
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

    private static func makeTorSession(
        host: String,
        port: UInt16,
        context: IsolationContext,
        epochNonce: String
    ) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        // Tor sessions talk exclusively to the local loopback Arti SOCKS5 proxy;
        // `waitsForConnectivity = true` can park WebSocket tasks silently after a
        // SOCKS5 refusal (status 5) instead of failing fast so callers can rotate
        // circuits and retry with backoff.
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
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
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        cfg.urlCache = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        return URLSession(configuration: cfg)
    }
}
