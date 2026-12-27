//
// CashuTor.swift
// bitchat
//
// Sends the wallet's mint traffic through Tor when bitchat is set to use Tor.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Network
import Tor

enum CashuTor {
    @MainActor private static var hold: UUID?

    /// What the wallet library must find in `https_proxy`: the bridge when bitchat is set to use
    /// Tor, nil when it connects directly. Throws rather than name a route that is not Tor.
    static func proxy() throws -> String? {
        guard NetworkActivationService.persistedTorPreference() else { return nil }
        guard let address = CashuTorBridge.shared.address() else { throw CashuPaymentError("Tor is not ready") }
        return address
    }

    /// Whether Tor is up within `seconds`. Without location access, a favourite or a channel
    /// bitchat leaves Tor off and the mint would stay out of reach, so the wallet asks for Tor
    /// alone, with the hold a panic wipe uses for its last request: relays stay disconnected.
    static func ready(within seconds: TimeInterval) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            let online = await MainActor.run {
                // Without a network bitchat shuts Tor down: the mint is out of reach now, as it is for a direct request.
                guard NetworkActivationService.shared.isNetworkReachable else { return false }
                if hold == nil, !TorManager.shared.isReadyOrStarting {
                    hold = NetworkActivationService.shared.beginTemporaryTorForPanicRevocation()
                }
                return true
            }
            guard online else { return false }
            if await TorManager.shared.awaitReady(timeout: end - ProcessInfo.processInfo.systemUptime) { return true }
            // Tor restarts on every return to the foreground and answers "not ready" at once: ask again until the time is up.
            guard ProcessInfo.processInfo.systemUptime + 0.2 < end, (try? await Task.sleep(nanoseconds: 200_000_000)) != nil else { return false }
        }
    }

    /// A panic wipe drops every hold: the wallet asks again the next time it needs its mint.
    @MainActor static func forgetHold() { hold = nil }
}

/// The wallet library (cdk) takes an HTTP CONNECT proxy and nothing else, and Tor here is a SOCKS5
/// port with a password. This listens on a loopback port and passes each CONNECT on through Tor.
/// TLS stays end to end between the library and the mint.
final class CashuTorBridge: @unchecked Sendable {
    static let shared = CashuTorBridge(
        proxy: { TorURLSession.shared.proxyConfiguration(for: .cashu) },
        ready: { await CashuTor.ready(within: 30) }
    )

    private let proxy: @Sendable () -> ProxyConfiguration?
    private let ready: @Sendable () async -> Bool
    /// Any app on the device can reach a loopback port: only a caller that knows this is passed on.
    private let secret = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    private let queue = DispatchQueue(label: "chat.bitchat.cashu.tor")
    private let lock = NSLock()
    private var listener: NWListener?

    init(proxy: @escaping @Sendable () -> ProxyConfiguration?, ready: @escaping @Sendable () async -> Bool) {
        self.proxy = proxy
        self.ready = ready
    }

    /// The bridge's address with its secret, listening from the first call on. Nil if it cannot listen.
    func address() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if listener == nil {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            parameters.acceptLocalOnly = true
            guard let started = try? NWListener(using: parameters) else { return nil }
            let settled = DispatchSemaphore(value: 0)
            started.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    settled.signal()
                case .failed, .cancelled:
                    // iOS takes the port away from a suspended app: the next call listens again.
                    settled.signal()
                    self?.drop(started)
                default:
                    break
                }
            }
            started.newConnectionHandler = { [weak self] in self?.serve($0) }
            started.start(queue: queue)
            _ = settled.wait(timeout: .now() + 2)
            listener = started
        }
        guard let port = listener?.port?.rawValue, port != 0 else { return nil }
        return "http://cashu:\(secret)@127.0.0.1:\(port)"
    }

    private func drop(_ dead: NWListener) {
        dead.cancel()
        lock.lock()
        if listener === dead { listener = nil }
        lock.unlock()
    }

    /// The host and port a CONNECT request names, or nil unless the request carries `secret`.
    static func target(of head: String, secret: String) -> (host: String, port: UInt16)? {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        let credential = "Basic " + Data("cashu:\(secret)".utf8).base64EncodedString()
        guard request.count == 3, request[0] == "CONNECT",
              lines.dropFirst().contains(where: { line in
                  let field = line.split(separator: ":", maxSplits: 1)
                  return field.count == 2 && field[0].lowercased() == "proxy-authorization"
                      && field[1].trimmingCharacters(in: .whitespaces) == credential
              }),
              let colon = request[1].lastIndex(of: ":"), colon != request[1].startIndex,
              let port = UInt16(request[1][request[1].index(after: colon)...]), port != 0 else { return nil }
        return (String(request[1][..<colon]), port)
    }

    private func serve(_ client: NWConnection) {
        client.start(queue: queue)
        read(client, Data())
    }

    private func read(_ client: NWConnection, _ sofar: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else { return client.cancel() }
            let head = sofar + data
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                return head.count < 8192 ? self.read(client, head) : client.cancel()
            }
            guard let request = String(bytes: head[..<end.lowerBound], encoding: .utf8),
                  let target = Self.target(of: request, secret: self.secret),
                  let port = NWEndpoint.Port(rawValue: target.port) else {
                cashuDebugLog("tor bridge: turned away a request without the secret")
                return self.refuse(client, "407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"cashu\"")
            }
            let early = head[end.upperBound...]
            Task {
                // No Tor, no connection: nothing here ever reaches the mint directly.
                guard await self.ready(), let proxy = self.proxy() else {
                    cashuDebugLog("tor bridge: Tor is not up, \(target.host) not reached")
                    return self.refuse(client)
                }
                let context = NWParameters.PrivacyContext(description: "cashu")
                context.proxyConfigurations = [proxy]
                let parameters = NWParameters.tcp
                parameters.setPrivacyContext(context)
                // By name: Tor resolves it, this device never asks DNS for the mint.
                let mint = NWConnection(host: NWEndpoint.Host.name(target.host, nil), port: port, using: parameters)
                mint.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        cashuDebugLog("tor bridge: \(target.host):\(target.port) through Tor")
                        mint.stateUpdateHandler = nil
                        client.send(content: Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                        if !early.isEmpty { mint.send(content: early, completion: .contentProcessed { _ in }) }
                        Self.pump(client, mint)
                        Self.pump(mint, client)
                    case .waiting, .failed, .cancelled:
                        // Waiting means Tor refused: never wait for another path.
                        cashuDebugLog("tor bridge: \(target.host) not reached: \(state)")
                        mint.stateUpdateHandler = nil
                        mint.cancel()
                        self.refuse(client)
                    default:
                        break
                    }
                }
                mint.start(queue: self.queue)
            }
        }
    }

    private func refuse(_ client: NWConnection, _ status: String = "502 Bad Gateway") {
        client.send(content: Data("HTTP/1.1 \(status)\r\n\r\n".utf8), completion: .contentProcessed { _ in client.cancel() })
    }

    /// Copies one direction until either side ends, then closes both.
    private static func pump(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
            guard let data, !data.isEmpty else {
                from.cancel()
                return to.cancel()
            }
            to.send(content: data, completion: .contentProcessed { failed in
                if failed != nil || done || error != nil {
                    from.cancel()
                    to.cancel()
                } else {
                    pump(from, to)
                }
            })
        }
    }
}
