import Foundation
#if os(macOS)
import CFNetwork
#endif

/// Provides a shared URLSession that routes traffic via Tor's SOCKS5 proxy
/// when Tor is enforced/ready. Allows swapping between proxied and direct
/// sessions so UI can toggle Tor usage at runtime.
public final class TorURLSession: @unchecked Sendable {
    public static let shared = TorURLSession()

    private let lock = NSLock()

    // Lazily instantiated so an unused clearnet (or Tor) session is never
    // allocated until that mode is actually active.
    private var defaultSession: URLSession?
    private var torSession: URLSession?
    private var useTorProxy: Bool = true

    public var session: URLSession {
        lock.lock()
        defer { lock.unlock() }
        if useTorProxy {
            if let existing = torSession { return existing }
            let created = Self.makeTorSession()
            torSession = created
            return created
        } else {
            if let existing = defaultSession { return existing }
            let created = Self.makeDefaultSession()
            defaultSession = created
            return created
        }
    }

    // Invalidate existing sessions so new clients bind cleanly after a Tor restart
    // or proxy mode transition without eagerly creating unused sessions.
    public func rebuild() {
        lock.lock()
        let oldDefault = defaultSession
        let oldTor = torSession
        defaultSession = nil
        torSession = nil
        lock.unlock()

        oldDefault?.finishTasksAndInvalidate()
        oldTor?.finishTasksAndInvalidate()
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

    private static func makeTorSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = true
        let host = TorProxyDefaults.host
        let port = TorProxyDefaults.port
        #if os(macOS)
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: host,
            kCFNetworkProxiesSOCKSPort as String: port
        ]
        #else
        // iOS: CFNetwork SOCKS proxy keys are unavailable at compile time.
        cfg.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": host,
            "SOCKSPort": port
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
