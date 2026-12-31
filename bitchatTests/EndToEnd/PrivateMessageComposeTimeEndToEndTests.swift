//
// PrivateMessageComposeTimeEndToEndTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Two real `BLEService` instances with packets carried in-process. They check
/// that a direct message keeps its retained compose time on the wire only for a
/// peer that proved the capability in the current session, and that the live
/// mesh receiver shows that time without touching the outer packet timestamp.
@Suite("Private message compose time end to end", .serialized)
struct PrivateMessageComposeTimeEndToEndTests {

    // MARK: - Capture helpers

    private final class PacketTap: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [BitchatPacket] = []

        func record(_ packet: BitchatPacket) {
            lock.lock(); packets.append(packet); lock.unlock()
        }

        func encryptedPackets() -> [BitchatPacket] {
            lock.lock(); defer { lock.unlock() }
            return packets.filter { $0.type == MessageType.noiseEncrypted.rawValue }
        }
    }

    private final class MutableClock: @unchecked Sendable {
        var now: Date

        init(_ now: Date) {
            self.now = now
        }
    }

    private struct PrivateMessageDelivery {
        let payload: Data
        let timestamp: Date
    }

    /// Records only live `.privateMessage` Noise payloads, with the time the
    /// transport hands to the UI.
    private final class PrivateMessageCapture: TransportEventDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var deliveries: [PrivateMessageDelivery] = []

        @MainActor
        func didReceiveTransportEvent(_ event: TransportEvent) {
            guard case let .noisePayloadReceived(_, type, payload, timestamp) = event,
                  type == .privateMessage else { return }
            lock.lock()
            deliveries.append(PrivateMessageDelivery(payload: payload, timestamp: timestamp))
            lock.unlock()
        }

        func snapshot() -> [PrivateMessageDelivery] {
            lock.lock(); defer { lock.unlock() }
            return deliveries
        }
    }

    // MARK: - Setup helpers

    private func makeService() -> BLEService {
        let keychain = MockKeychain()
        let service = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        return service
    }

    /// A whole-second compose time well before "now", so the envelope time is
    /// later and the retained time is exact on the millisecond wire.
    private func makeComposeTime(secondsAgo: TimeInterval = 3_600) -> Date {
        Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - secondsAgo)
    }

    /// Runs the Noise handshake in-process and returns each side's first
    /// outbound encrypted packet, which is its authenticated peer state (`0x21`).
    /// Nothing is delivered to the other side yet.
    private func handshake(
        alice: BLEService,
        bob: BLEService
    ) async throws -> (alice: BitchatPacket, bob: BitchatPacket) {
        let aliceTap = PacketTap()
        let bobTap = PacketTap()
        alice._test_onOutboundPacket = aliceTap.record
        bob._test_onOutboundPacket = bobTap.record

        let first = try alice._test_noiseInitiateHandshake(with: bob.myPeerID)
        let second = try #require(
            try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: first)
        )
        let third = try #require(
            try alice._test_noiseProcessHandshakeMessage(from: bob.myPeerID, message: second)
        )
        _ = try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: third)
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))
        #expect(bob.canDeliverSecurely(to: alice.myPeerID))

        let emitted = await TestHelpers.waitUntil(
            {
                !aliceTap.encryptedPackets().isEmpty && !bobTap.encryptedPackets().isEmpty
            },
            timeout: TestConstants.longTimeout
        )
        #expect(emitted)
        await alice._test_drainNoiseMessagePipeline()
        await bob._test_drainNoiseMessagePipeline()
        alice._test_onOutboundPacket = nil
        bob._test_onOutboundPacket = nil
        return (
            try #require(aliceTap.encryptedPackets().first),
            try #require(bobTap.encryptedPackets().first)
        )
    }

    /// A session where both sides proved their capabilities (current builds).
    private func establishCapableSession(alice: BLEService, bob: BLEService) async throws {
        let proofs = try await handshake(alice: alice, bob: bob)
        bob._test_handlePacket(proofs.alice, fromPeerID: alice.myPeerID)
        alice._test_handlePacket(proofs.bob, fromPeerID: bob.myPeerID)
        await alice._test_drainNoiseMessagePipeline()
        await bob._test_drainNoiseMessagePipeline()
        alice._test_onOutboundPacket = nil
        bob._test_onOutboundPacket = nil
    }

    /// Alice's outbound DM packets since `tap` started, handed to Bob in order.
    /// Returns the first live private message Bob delivers to his UI.
    private func deliverToBob(
        _ packets: [BitchatPacket],
        from alice: BLEService,
        to bob: BLEService,
        capture: PrivateMessageCapture
    ) async throws -> PrivateMessageDelivery {
        for packet in packets {
            bob._test_handlePacket(packet, fromPeerID: alice.myPeerID)
        }
        let delivered = await TestHelpers.waitUntil(
            { !capture.snapshot().isEmpty },
            timeout: TestConstants.longTimeout
        )
        #expect(delivered)
        return try #require(capture.snapshot().first)
    }

    private func millisecondsNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    @Test func peerWithoutAuthenticatedStateGetsTheLegacyBytes() async throws {
        let alice = makeService()
        let bob = makeService()
        let capture = PrivateMessageCapture()
        bob.eventDelegate = capture
        // The session is established, but neither side's `0x21` was delivered.
        _ = try await handshake(alice: alice, bob: bob)
        let composed = makeComposeTime()

        let tap = PacketTap()
        alice._test_onOutboundPacket = tap.record
        alice.sendPrivateMessage("unknown peer", to: bob.myPeerID, messageID: "pm-unknown", composeTime: composed)
        let sent = await TestHelpers.waitUntil(
            { !tap.encryptedPackets().isEmpty },
            timeout: TestConstants.longTimeout
        )
        #expect(sent)
        let packets = tap.encryptedPackets()

        let delivery = try await deliverToBob(packets, from: alice, to: bob, capture: capture)

        let legacy = try #require(
            PrivateMessagePacket(messageID: "pm-unknown", content: "unknown peer").encode()
        )
        #expect(delivery.payload == legacy)
        #expect(PrivateMessagePacket.decode(from: delivery.payload)?.composeTime == nil)
        // No retained time: the UI shows the envelope time, as before.
        let outer = try #require(packets.last)
        #expect(delivery.timestamp == Date(timeIntervalSince1970: Double(outer.timestamp) / 1000))
        #expect(delivery.timestamp != composed)
    }

    // MARK: - Router retry through the real transport

    @Test @MainActor
    func routerRetryOverTheRealTransportKeepsTheOriginalComposeTime() async throws {
        let alice = makeService()
        let bob = makeService()
        let capture = PrivateMessageCapture()
        bob.eventDelegate = capture
        try await establishCapableSession(alice: alice, bob: bob)
        alice._test_seedConnectedPeer(
            bob.myPeerID,
            nickname: "Bob",
            noisePublicKey: bob.noiseStaticPublicKeyData()
        )

        // The router composes the message an hour ago, then retries it now.
        let composed = makeComposeTime()
        let clock = MutableClock(composed)
        let router = MessageRouter(transports: [alice], now: { clock.now })
        let tap = PacketTap()
        alice._test_onOutboundPacket = tap.record

        router.sendPrivate("retry me", to: bob.myPeerID, recipientNickname: "Bob", messageID: "pm-router")
        let firstSent = await TestHelpers.waitUntil(
            { tap.encryptedPackets().count >= 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(firstSent)
        let sentBeforeRetry = tap.encryptedPackets().count

        clock.now = composed.addingTimeInterval(3_600)
        router.retrySecurePrivateMessagesAfterAuthentication(for: [bob.myPeerID])
        let retried = await TestHelpers.waitUntil(
            { tap.encryptedPackets().count > sentBeforeRetry },
            timeout: TestConstants.longTimeout
        )
        #expect(retried)

        // Bob receives the first send and the retry. Both show the original
        // time, although the router clock moved an hour between them.
        let packets = tap.encryptedPackets()
        _ = try await deliverToBob(packets, from: alice, to: bob, capture: capture)
        let twoDelivered = await TestHelpers.waitUntil(
            { capture.snapshot().count == 2 },
            timeout: TestConstants.longTimeout
        )
        #expect(twoDelivered)

        for delivery in capture.snapshot() {
            let message = try #require(PrivateMessagePacket.decode(from: delivery.payload))
            #expect(message.messageID == "pm-router")
            #expect(message.composeTime == composed)
            #expect(delivery.timestamp == composed)
        }
        // Every outer packet is stamped when it is sent, inside the skew limit.
        for packet in packets {
            let skewMs = abs(Int64(packet.timestamp) - millisecondsNow())
            #expect(skewMs < Int64(TransportConfig.bleMaxTimestampSkewMs))
        }
    }

}
