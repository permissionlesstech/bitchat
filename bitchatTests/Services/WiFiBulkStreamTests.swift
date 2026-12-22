//
// WiFiBulkStreamTests.swift
// bitchatTests
//
// Runs the live Wi-Fi bulk send loop over a real TCP connection on 127.0.0.1.
// The fake link in `TriBandRadioTests` replaces this loop, so it cannot test it.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Network
import os
import Testing
@testable import bitchat

struct WiFiBulkStreamTests {
    /// The loop sends slices of 65,536 bytes. The sizes cover no slice, one
    /// slice, a full slice, one byte more, two full slices, and many slices.
    @Test(arguments: [0, 1, 65_536, 65_537, 131_072, 1_000_000])
    func receiverGetsEveryByteAndTheEndOfTheStream(byteCount: Int) async throws {
        let payload = Data((0..<byteCount).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let link = try LoopbackStream(sending: payload)
        defer { link.cancel() }

        let ended = await TestHelpers.waitUntil { link.receiver.withLock { $0.sawEnd } }

        #expect(ended, "the end of the stream did not arrive")
        #expect(link.receiver.withLock { $0.bytes } == payload)
        let succeeded = await TestHelpers.waitUntil { link.succeeded.withLock { $0 } == true }
        #expect(succeeded)
    }
}

/// Sends `payload` with the live send loop to a receiver that reads everything.
private final class LoopbackStream: Sendable {
    struct Received {
        var bytes = Data()
        var sawEnd = false
    }

    let receiver = OSAllocatedUnfairLock(initialState: Received())
    /// `nil` until the send loop reports its result.
    let succeeded = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    private let backend = LiveNetworkWiFiBulkBackend()
    private let queue = DispatchQueue(label: "wifibulk.stream.test")
    private let listener: NWListener
    private let connections = OSAllocatedUnfairLock(initialState: [NWConnection]())

    init(sending payload: Data) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.withLock { $0.append(connection) }
            connection.start(queue: self.queue)
            self.backend.streamBytes(payload, over: connection, onProgress: { _ in }, completion: { [weak self] result in
                self?.succeeded.withLock { $0 = (try? result.get()) != nil }
            })
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = self.listener.port else { return }
            let connection = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
            self.connections.withLock { $0.append(connection) }
            connection.start(queue: self.queue)
            self.receive(on: connection)
        }
        listener.start(queue: queue)
    }

    func cancel() {
        listener.cancel()
        connections.withLock { $0 }.forEach { $0.cancel() }
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.receiver.withLock {
                $0.bytes.append(data ?? Data())
                $0.sawEnd = isComplete
            }
            if !isComplete, error == nil {
                self.receive(on: connection)
            }
        }
    }
}
