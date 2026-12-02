import Foundation
import Network

/// Provides shared URLSessions that route traffic via Tor's SOCKS5 proxy
/// when Tor is enforced/ready, with RFC 1929 per-context stream isolation so
/// Nostr relays, relay directories, Blossom media, Cashu mints, and Push Gateway
/// requests do not share Tor circuits.
public final class TorURLSession: @unchecked Sendable {
    public enum IsolationContext: String, Hashable, Sendable, CaseIterable {
        case defaultContext = "default"
        case nostr = "nostr"
        case directory = "directory"
        case blossom = "blossom"
        case cashu = "cashu"
        case push = "push"
    }

    public static let shared = TorURLSession()

    private let socksHost: String
    private let socksPort: UInt16

    public convenience init() {
        self.init(socksHost: TorProxyDefaults.host, socksPort: TorProxyDefaults.port)
    }

    public init(socksHost: String, socksPort: Int) {
        self.socksHost = socksHost
        self.socksPort = UInt16(clamping: socksPort)
    }

    private let lock = NSLock()

    // Lazily instantiated so an unused clearnet (or Tor) session is never
    // allocated until that mode is actually active.
    private var defaultSession: URLSession?
    private var torSessions: [IsolationContext: URLSession] = [:]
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

    public func session(for context: IsolationContext) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if useTorProxy {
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

    // Invalidate existing sessions and rotate the SOCKS5 isolation epoch nonce so
    // new clients bind cleanly to fresh Tor circuits after a Tor restart, proxy
    // mode transition, or panic wipe.
    public func rebuild() {
        lock.lock()
        let oldDefault = defaultSession
        let oldTorSessions = Array(torSessions.values)
        defaultSession = nil
        torSessions.removeAll()
        isolationEpochNonce = UUID().uuidString
        lock.unlock()

        oldDefault?.finishTasksAndInvalidate()
        for oldTor in oldTorSessions {
            oldTor.finishTasksAndInvalidate()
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
