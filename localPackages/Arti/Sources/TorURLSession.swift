import Foundation
import CFNetwork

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

    public init() {}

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

    public func session(for context: IsolationContext) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if useTorProxy {
            if let existing = torSessions[context] { return existing }
            let created = Self.makeTorSession(context: context, epochNonce: isolationEpochNonce)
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

    private static func makeTorSession(context: IsolationContext, epochNonce: String) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        let host = TorProxyDefaults.host
        let port = TorProxyDefaults.port
        #if os(macOS)
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: host,
            kCFNetworkProxiesSOCKSPort as String: port,
            kCFProxyUsernameKey as String: context.rawValue,
            kCFProxyPasswordKey as String: epochNonce
        ]
        #else
        // iOS: CFNetwork SOCKS proxy keys are unavailable at compile time.
        cfg.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": host,
            "SOCKSPort": port,
            kCFProxyUsernameKey as String: context.rawValue,
            kCFProxyPasswordKey as String: epochNonce
        ]
        #endif
        return URLSession(configuration: cfg)
    }

    private static func makeDefaultSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg)
    }
}
