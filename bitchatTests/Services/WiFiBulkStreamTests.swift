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
        let link = try LoopbackStream(sending: payload, receiver: .readsEverythingThenCloses)
        defer { link.cancel() }

        let ended = await TestHelpers.waitUntil { link.received.withLock { $0.sawEnd } }

        #expect(ended, "the end of the stream did not arrive")
        #expect(link.received.withLock { $0.bytes } == payload)
        let reported = await TestHelpers.waitUntil { link.succeeded.withLock { $0 } != nil }
        #expect(reported)
        #expect(link.succeeded.withLock { $0 } == true)
    }

    /// The network stack takes the last bytes before the receiver has them.
    /// Only the close shows that the receiver read the stream.
    @Test(arguments: [0, 20_000, 1_000_000])
    func senderWaitsUntilTheReceiverCloses(byteCount: Int) async throws {
        let link = try LoopbackStream(sending: Data(count: byteCount), receiver: .readsEverything)
        defer { link.cancel() }
        let ended = await TestHelpers.waitUntil { link.received.withLock { $0.sawEnd } }
        #expect(ended)

        let reportedEarly = await TestHelpers.waitUntil(
            { link.succeeded.withLock { $0 } != nil },
            timeout: TestConstants.negativeWaitWindow
        )
        #expect(!reportedEarly, "the sender reported a result before the receiver closed")

        link.closeReceiver()
        let reported = await TestHelpers.waitUntil { link.succeeded.withLock { $0 } != nil }
        #expect(reported)
        #expect(link.succeeded.withLock { $0 } == true)
    }

    /// 20,000 bytes fit into the socket buffers, so every send succeeds and
    /// only the close shows the failure. 1,000,000 bytes do not fit.
    @Test(arguments: [20_000, 1_000_000])
    func receiverThatClosesEarlyIsAFailure(byteCount: Int) async throws {
        let link = try LoopbackStream(sending: Data(count: byteCount), receiver: .closesAfterOneByte)
        defer { link.cancel() }

        let reported = await TestHelpers.waitUntil { link.succeeded.withLock { $0 } != nil }

        #expect(reported)
        #expect(link.succeeded.withLock { $0 } == false)
    }

    /// The protocol has no reply on this connection.
    @Test func receiverThatSendsAByteIsAFailure() async throws {
        let link = try LoopbackStream(sending: Data(count: 20_000), receiver: .readsEverythingThenSendsAByte)
        defer { link.cancel() }

        let reported = await TestHelpers.waitUntil { link.succeeded.withLock { $0 } != nil }

        #expect(reported)
        #expect(link.succeeded.withLock { $0 } == false)
    }
}

/// Sends `payload` with the live send loop to a receiver on 127.0.0.1.
private final class LoopbackStream: Sendable {
    enum Receiver {
        case readsEverything
        case readsEverythingThenCloses
        case readsEverythingThenSendsAByte
        case closesAfterOneByte
    }

    struct Received {
        var bytes = Data()
        var sawEnd = false
    }

    let received = OSAllocatedUnfairLock(initialState: Received())
    /// `nil` until the send loop reports its result.
    let succeeded = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    private let backend = LiveNetworkWiFiBulkBackend()
    private let queue = DispatchQueue(label: "wifibulk.stream.test")
    private let listener: NWListener
    private let receiver: Receiver
    private let senderConnection = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)
    private let receiverConnection = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)

    init(sending payload: Data, receiver: Receiver) throws {
        self.receiver = receiver
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.senderConnection.withLock { $0 = connection }
            connection.start(queue: self.queue)
            self.backend.streamBytes(payload, over: connection, onProgress: { _ in }, completion: { [weak self] result in
                self?.succeeded.withLock { $0 = (try? result.get()) != nil }
            })
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = self.listener.port else { return }
            let connection = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
            self.receiverConnection.withLock { $0 = connection }
            connection.start(queue: self.queue)
            self.receive(on: connection)
        }
        listener.start(queue: queue)
    }

    func closeReceiver() {
        receiverConnection.withLock { $0 }?.cancel()
    }

    func cancel() {
        listener.cancel()
        closeReceiver()
        senderConnection.withLock { $0 }?.cancel()
    }

    private func receive(on connection: NWConnection) {
        let maximumLength = receiver == .closesAfterOneByte ? 1 : 65_536
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.received.withLock {
                $0.bytes.append(data ?? Data())
                $0.sawEnd = isComplete
            }
            if self.receiver == .closesAfterOneByte {
                connection.cancel()
            } else if isComplete {
                self.finish(connection)
            } else if error == nil {
                self.receive(on: connection)
            }
        }
    }

    private func finish(_ connection: NWConnection) {
        switch receiver {
        case .readsEverythingThenCloses:
            connection.cancel()
        case .readsEverythingThenSendsAByte:
            connection.send(content: Data([1]), completion: .contentProcessed { _ in })
        case .readsEverything, .closesAfterOneByte:
            break
        }
    }
}
