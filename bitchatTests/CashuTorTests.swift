//
// CashuTorTests.swift
// bitchatTests
//
// Mint traffic follows the Tor setting: what the bridge passes on, and that a
// request of the wallet library really arrives at the SOCKS proxy.
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Network
import Testing
@testable import bitchat

/// A SOCKS5 server that records what it is asked to reach and then hangs up.
private final class RecordingSocks: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "chat.bitchat.tests.socks")
    private let lock = NSLock()
    private var record: [String] = []

    var asked: [String] { lock.withLock { record } }
    var proxy: ProxyConfiguration {
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: listener.port!))
        proxy.applyCredential(username: "cashu", password: "isolation")
        proxy.allowFailover = false
        return proxy
    }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        ready.wait()
    }

    deinit { listener.cancel() }

    private func take(_ connection: NWConnection, _ count: Int, _ then: @escaping @Sendable ([UInt8]) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
            guard let data, data.count == count else { return connection.cancel() }
            then([UInt8](data))
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        take(connection, 2) { hello in                                   // version, number of methods
            self.take(connection, Int(hello[1])) { _ in
                connection.send(content: Data([5, 2]), completion: .contentProcessed { _ in })  // name and password
                self.take(connection, 2) { auth in                       // version, length of the name
                    self.take(connection, Int(auth[1]) + 1) { name in    // the name, length of the password
                        self.take(connection, Int(name.last!)) { _ in
                            connection.send(content: Data([1, 0]), completion: .contentProcessed { _ in })
                            self.take(connection, 5) { request in        // version, command, reserved, address type, length
                                guard request[3] == 3 else {
                                    self.lock.withLock { self.record.append("an address, not a name (type \(request[3]))") }
                                    return connection.cancel()
                                }
                                self.take(connection, Int(request[4]) + 2) { target in
                                    let host = String(bytes: target.dropLast(2), encoding: .utf8) ?? "?"
                                    let port = Int(target[target.count - 2]) << 8 | Int(target[target.count - 1])
                                    self.lock.withLock {
                                        self.record.append("\(String(bytes: name.dropLast(), encoding: .utf8) ?? "?") \(host):\(port)")
                                    }
                                    connection.send(content: Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]), completion: .contentProcessed { _ in
                                        connection.cancel()
                                    })
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct CashuTorTests {
    @Test func theBridgePassesOnOnlyARequestWithItsSecret() {
        let credential = "Basic " + Data("cashu:s3cret".utf8).base64EncodedString()
        let known = "Proxy-Authorization: \(credential)"
        let target = CashuTorBridge.target(of: "CONNECT mint.example:443 HTTP/1.1\r\n\(known)", secret: "s3cret")
        #expect(target?.host == "mint.example")
        #expect(target?.port == 443)
        // The header's name in any case, as HTTP allows.
        #expect(CashuTorBridge.target(of: "CONNECT mint.example:3338 HTTP/1.1\r\nproxy-authorization:\(credential)", secret: "s3cret")?.port == 3338)
        #expect(CashuTorBridge.target(of: "CONNECT mint.example:443 HTTP/1.1", secret: "s3cret") == nil)
        #expect(CashuTorBridge.target(of: "CONNECT mint.example:443 HTTP/1.1\r\n\(known)", secret: "other") == nil)
        #expect(CashuTorBridge.target(of: "GET http://mint.example/ HTTP/1.1\r\n\(known)", secret: "s3cret") == nil)
        #expect(CashuTorBridge.target(of: "CONNECT mint.example HTTP/1.1\r\n\(known)", secret: "s3cret") == nil)
        #expect(CashuTorBridge.target(of: "CONNECT :443 HTTP/1.1\r\n\(known)", secret: "s3cret") == nil)
    }

    /// The whole way with the real wallet library: its request reaches the SOCKS proxy, asks for
    /// the mint by name (so this device never resolves it) and carries the wallet's own Tor identity.
    /// While Tor is not up the request fails and the proxy is never asked.
    @Test(.serialized, arguments: [true, false])
    func aMintRequestArrivesAtTheSocksProxyByName(torIsUp: Bool) async throws {
        let socks = try RecordingSocks()
        let bridge = CashuTorBridge(proxy: { socks.proxy }, ready: { torIsUp })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            unsetenv("https_proxy")
            try? FileManager.default.removeItem(at: directory)
        }
        nonisolated(unsafe) var torIsOn = true
        let wallet = CashuWallet(keychain: MockKeychain(), directory: directory, proxy: { torIsOn ? bridge.address() : nil })
        try await wallet.useMint("https://mint.example")

        // The proxy hangs up, so the invoice fails: what counts is where the request went.
        await #expect(throws: (any Error).self) { try await wallet.fundingInvoice(amount: 21) }
        #expect(socks.asked.contains("cashu mint.example:443") == torIsUp)

        // Tor switched off: the library loses its proxy with the wallet's next use of it.
        torIsOn = false
        await #expect(throws: (any Error).self) { try await wallet.fundingInvoice(amount: 21) }
        #expect(getenv("https_proxy") == nil)
    }
}
