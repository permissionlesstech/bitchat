import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLEDirectedRelaySpoolTests {
    @Test
    func enqueueDeduplicatesByRecipientAndMessageID() {
        let recipient = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool()

        let inserted = spool.enqueue(
            packet: makePacket(payload: [0x01]),
            recipient: recipient,
            messageID: "message-1",
            enqueuedAt: now
        )
        let duplicate = spool.enqueue(
            packet: makePacket(payload: [0x02]),
            recipient: recipient,
            messageID: "message-1",
            enqueuedAt: now
        )

        #expect(inserted)
        #expect(!duplicate)
        #expect(spool.count == 1)
    }

    @Test
    func drainUnexpiredReturnsFreshPacketsAndClearsSpool() {
        let recipient = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool()
        let freshPacket = makePacket(payload: [0x01])
        let expiredPacket = makePacket(payload: [0x02])

        spool.enqueue(packet: freshPacket, recipient: recipient, messageID: "fresh", enqueuedAt: now.advanced(by: .seconds(-1)))
        spool.enqueue(packet: expiredPacket, recipient: recipient, messageID: "old", enqueuedAt: now.advanced(by: .seconds(-20)))

        let drained = spool.drainUnexpired(now: now, window: 5)

        #expect(drained.count == 1)
        #expect(drained.first?.recipient == recipient)
        #expect(drained.first?.packet.payload == freshPacket.payload)
        #expect(spool.isEmpty)
    }

    @Test
    func pruneExpiredKeepsFreshPacketsAcrossRecipients() {
        let firstRecipient = PeerID(str: "1122334455667788")
        let secondRecipient = PeerID(str: "8877665544332211")
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool()

        spool.enqueue(packet: makePacket(payload: [0x01]), recipient: firstRecipient, messageID: "fresh-1", enqueuedAt: now)
        spool.enqueue(packet: makePacket(payload: [0x02]), recipient: secondRecipient, messageID: "fresh-2", enqueuedAt: now.advanced(by: .seconds(-2)))
        spool.enqueue(packet: makePacket(payload: [0x03]), recipient: secondRecipient, messageID: "old", enqueuedAt: now.advanced(by: .seconds(-10)))

        spool.pruneExpired(now: now, window: 5)

        #expect(spool.count == 2)
        let drained = spool.drainUnexpired(now: now, window: 5)
        #expect(Set(drained.map(\.recipient)) == Set([firstRecipient, secondRecipient]))
    }

    @Test
    func removeAllClearsStoredPackets() {
        var spool = BLEDirectedRelaySpool()

        spool.enqueue(
            packet: makePacket(payload: [0x01]),
            recipient: PeerID(str: "1122334455667788"),
            messageID: "message-1",
            enqueuedAt: ContinuousClock.now
        )
        spool.removeAll()

        #expect(spool.isEmpty)
    }

    // MARK: - Bounds

    @Test
    func enqueueEvictsOldestPastTheByteBudget() {
        let recipient = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool(capacity: 10, byteBudget: 250)

        for index in 0..<3 {
            spool.enqueue(
                packet: makePacket(payload: [UInt8](repeating: UInt8(index), count: 100)),
                recipient: recipient,
                messageID: "message-\(index)",
                enqueuedAt: now.advanced(by: .seconds(index))
            )
        }

        // 300 bytes against a 250-byte budget: only the oldest goes, though
        // the count cap is nowhere near. Survivors drain oldest-first.
        #expect(spool.count == 2)
        let drained = spool.drainUnexpired(now: now, window: 60)
        #expect(drained.map { $0.packet.payload.first } == [1, 2])
    }

    @Test
    func enqueueEvictsOldestPastTheCountCap() {
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool(capacity: 2, byteBudget: 1024)

        for index in 0..<3 {
            spool.enqueue(
                packet: makePacket(payload: [UInt8(index)]),
                recipient: PeerID(str: "112233445566778\(index)"),
                messageID: "message-\(index)",
                enqueuedAt: now
            )
        }

        #expect(spool.count == 2)
        let drained = spool.drainUnexpired(now: now, window: 60)
        #expect(drained.map { $0.packet.payload.first } == [1, 2])
    }

    @Test
    func packetLargerThanTheWholeBudgetIsRefusedWithoutEvicting() {
        let recipient = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool(capacity: 10, byteBudget: 250)
        spool.enqueue(packet: makePacket(payload: [0x01]), recipient: recipient, messageID: "small", enqueuedAt: now)

        let oversized = spool.enqueue(
            packet: makePacket(payload: [UInt8](repeating: 0x02, count: 251)),
            recipient: recipient,
            messageID: "oversized",
            enqueuedAt: now
        )

        #expect(!oversized)
        #expect(spool.drainUnexpired(now: now, window: 60).map { $0.packet.payload } == [Data([0x01])])
    }

    /// A relay with no onward link used to hold every spooled packet for the
    /// whole window with no count or byte limit, and a noiseEncrypted frame
    /// may decode to the framed-file cap: each ~1 KB on air pinned ~1.1 MB.
    @Test
    func defaultBoundsHoldAFramedFilePacketButNotAFloodOfThem() {
        let recipient = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now
        var spool = BLEDirectedRelaySpool()
        let inflated = Data(repeating: 0x41, count: FileTransferLimits.maxFramedFileBytes)

        for index in 0..<20 {
            let accepted = spool.enqueue(
                packet: makePacket(payload: inflated),
                recipient: recipient,
                messageID: "inflated-\(index)",
                enqueuedAt: now
            )
            #expect(accepted)
        }

        #expect(spool.count == TransportConfig.bleDirectedSpoolByteBudget / FileTransferLimits.maxFramedFileBytes)
        #expect(spool.count >= 1)
    }

    @Test
    func drainPreservesOriginalEnqueuedAtAndIngressPeerID() {
        let recipient = PeerID(str: "1122334455667788")
        let ingressPeer = PeerID(str: "aabbccddeeff0011")
        let t0 = ContinuousClock.now
        var spool = BLEDirectedRelaySpool()

        spool.enqueue(
            packet: makePacket(payload: [0x42]),
            recipient: recipient,
            messageID: "spooled-1",
            enqueuedAt: t0,
            ingressPeerID: ingressPeer
        )

        // Drain mid-window and re-enqueue with the preserved metadata (as
        // flushDirectedSpool does when no forward link is available yet).
        let firstDrain = spool.drainUnexpired(now: t0.advanced(by: .seconds(30)), window: 60)
        #expect(firstDrain.count == 1)
        #expect(firstDrain[0].enqueuedAt == t0)
        #expect(firstDrain[0].ingressPeerID == ingressPeer)

        spool.enqueue(
            packet: firstDrain[0].packet,
            recipient: firstDrain[0].recipient,
            messageID: "spooled-1",
            enqueuedAt: firstDrain[0].enqueuedAt,
            ingressPeerID: firstDrain[0].ingressPeerID
        )

        // Past the original 60s window, the entry expires instead of resetting.
        let expiredDrain = spool.drainUnexpired(now: t0.advanced(by: .seconds(61)), window: 60)
        #expect(expiredDrain.isEmpty)
    }

    // MARK: - Noise XX message 1

    /// Message 1 of a Noise XX handshake is dead once its initiator times
    /// out. A late copy that reaches a responder already answering a newer
    /// message 1 replaces that responder, so the handshake fails at message 3
    /// and the first DM after it is lost (#2273).
    private static let handshakeAgeCases: [(tag: UInt8, type: UInt8, size: Int, age: Duration)] = {
        let timeout = Duration.seconds(NoiseSecurityConstants.ordinaryHandshakeTimeout)
        let messageOne = NoiseSecurityConstants.xxInitialMessageSize
        let handshake = MessageType.noiseHandshake.rawValue
        return [
            // Message 1 while its initiator can still wait for message 2.
            (0x01, handshake, messageOne, timeout - .milliseconds(1)),
            // Message 1 at and after the initiator timeout.
            (0x02, handshake, messageOne, timeout),
            (0x03, handshake, messageOne, timeout + .seconds(5)),
            // Messages 2 and 3 keep the spool window.
            (0x04, handshake, 96, timeout + .seconds(5)),
            (0x05, handshake, 64, timeout + .seconds(5)),
            // A message-1-sized payload of another type keeps the window.
            (0x06, MessageType.noiseEncrypted.rawValue, messageOne, timeout + .seconds(5))
        ]
    }()
    private static let liveHandshakeAgeTags: [UInt8] = [0x01, 0x04, 0x05, 0x06]

    private func spoolWithHandshakeAgeCases(now: ContinuousClock.Instant) -> BLEDirectedRelaySpool {
        var spool = BLEDirectedRelaySpool()
        for item in Self.handshakeAgeCases {
            spool.enqueue(
                packet: makePacket(type: item.type, payload: Data(repeating: item.tag, count: item.size)),
                recipient: PeerID(str: "1122334455667788"),
                messageID: "case-\(item.tag)",
                enqueuedAt: now - item.age
            )
        }
        return spool
    }

    @Test
    func drainDropsNoiseMessageOneOnceItsInitiatorHasTimedOut() {
        let now = ContinuousClock.now
        var spool = spoolWithHandshakeAgeCases(now: now)

        let drained = spool.drainUnexpired(now: now, window: 60)

        #expect(drained.map { $0.packet.payload.first } == Self.liveHandshakeAgeTags)
    }

    @Test
    func pruneDropsNoiseMessageOneOnceItsInitiatorHasTimedOut() {
        let now = ContinuousClock.now
        var spool = spoolWithHandshakeAgeCases(now: now)

        spool.pruneExpired(now: now, window: 60)

        #expect(spool.count == Self.liveHandshakeAgeTags.count)
        #expect(spool.drainUnexpired(now: now, window: 60).map { $0.packet.payload.first } == Self.liveHandshakeAgeTags)
    }

    @Test
    func spoolWindowShorterThanTheInitiatorTimeoutStillBoundsMessageOne() {
        let now = ContinuousClock.now
        let messageOne = NoiseSecurityConstants.xxInitialMessageSize
        var spool = BLEDirectedRelaySpool()
        spool.enqueue(
            packet: makePacket(type: MessageType.noiseHandshake.rawValue, payload: Data(repeating: 0x01, count: messageOne)),
            recipient: PeerID(str: "1122334455667788"),
            messageID: "inside-window",
            enqueuedAt: now - .seconds(3)
        )
        spool.enqueue(
            packet: makePacket(type: MessageType.noiseHandshake.rawValue, payload: Data(repeating: 0x02, count: messageOne)),
            recipient: PeerID(str: "1122334455667788"),
            messageID: "outside-window",
            enqueuedAt: now - .seconds(7)
        )

        let drained = spool.drainUnexpired(now: now, window: 5)

        #expect(drained.map { $0.packet.payload.first } == [0x01])
    }

    @Test
    func enqueueChargesRetainedCompressedWireBytes() throws {
        let recipient = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now
        let payload = Data(repeating: 0x41, count: 100)
        // Stored DEFLATE block is 105 bytes, so total retained memory is 205 bytes.
        let recipientID = try #require(Data(hexString: recipient.id))
        let packet = try makeCompressedWirePacket(payload: payload, recipientID: recipientID)
        #expect(packet.payload.count == 100)
        #expect(packet.retainedPayloadBytes == 205)

        // A budget that fits payload.count (100) but not retainedPayloadBytes (205) rejects it.
        var tightSpool = BLEDirectedRelaySpool(capacity: 10, byteBudget: 150)
        let acceptedTight = tightSpool.enqueue(packet: packet, recipient: recipient, messageID: "m1", enqueuedAt: now)
        #expect(!acceptedTight)
        #expect(tightSpool.isEmpty)

        // A budget that holds one compressed packet (205) but not two (410) evicts the first.
        var evictingSpool = BLEDirectedRelaySpool(capacity: 10, byteBudget: 300)
        let acceptedFirst = evictingSpool.enqueue(packet: packet, recipient: recipient, messageID: "m1", enqueuedAt: now)
        let acceptedSecond = evictingSpool.enqueue(packet: packet, recipient: recipient, messageID: "m2", enqueuedAt: now)
        #expect(acceptedFirst)
        #expect(acceptedSecond)
        #expect(evictingSpool.count == 1)
    }

    private func makeCompressedWirePacket(payload: Data, recipientID: Data) throws -> BitchatPacket {
        var stored = Data([0x01])
        let len = UInt16(payload.count)
        let nlen = ~len
        stored.append(contentsOf: [UInt8(len & 0xFF), UInt8(len >> 8), UInt8(nlen & 0xFF), UInt8(nlen >> 8)])
        stored.append(payload)

        var frame = Data([2, MessageType.noiseEncrypted.rawValue, TransportConfig.messageTTLDefault])
        var tsBE = UInt64(1234).bigEndian
        withUnsafeBytes(of: &tsBE) { frame.append($0.bindMemory(to: UInt8.self)) }
        frame.append(BinaryProtocol.Flags.hasRecipient | BinaryProtocol.Flags.isCompressed)
        var lenBE = UInt32(4 + stored.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append($0.bindMemory(to: UInt8.self)) }
        frame.append(Data(hexString: "8877665544332211") ?? Data())
        frame.append(recipientID)
        var origBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &origBE) { frame.append($0.bindMemory(to: UInt8.self)) }
        frame.append(stored)
        return try #require(BinaryProtocol.decode(frame))
    }

    private func makePacket(payload: [UInt8]) -> BitchatPacket {
        makePacket(payload: Data(payload))
    }

    private func makePacket(type: UInt8 = MessageType.noiseEncrypted.rawValue, payload: Data) -> BitchatPacket {
        BitchatPacket(
            type: type,
            senderID: Data(hexString: "8877665544332211") ?? Data(),
            recipientID: Data(hexString: "1122334455667788"),
            timestamp: 1234,
            payload: payload,
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
    }
}
