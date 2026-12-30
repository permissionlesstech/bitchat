//
// BitchatPacketRelayInvariantDigestTests.swift
// BitFoundationTests
//
// The digest that duplicate suppression keys on covers what a packet's
// authentication covers, including the wire encoding of a signed payload.
//

import Foundation
import Testing
@testable import BitFoundation

struct BitchatPacketRelayInvariantDigestTests {
    private let payload = Data(repeating: 0x41, count: 600)
    private let signature = Data(repeating: 0x5A, count: 64)

    private func packet(signature: Data?, wirePayload: WirePayloadEncoding?) -> BitchatPacket {
        BitchatPacket(
            type: 0x02,
            senderID: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]),
            recipientID: nil,
            timestamp: 1_700_000_000_000,
            payload: payload,
            signature: signature,
            ttl: 5,
            wirePayload: wirePayload
        )
    }

    private func digest(_ packet: BitchatPacket) -> String {
        packet.relayInvariantDigestHex(bytes: 8)
    }

    /// A signature covers the compressed bytes, so a copy that compresses
    /// the same payload differently fails verification. It must not share
    /// the identity of the packet that passes.
    @Test func signedPacketWithOtherCompressedBytesIsADifferentPacket() {
        let received = packet(signature: signature, wirePayload: .compressed(Data([0x01, 0x02, 0x03])))
        let recompressed = packet(signature: signature, wirePayload: .compressed(Data([0x01, 0x02, 0x04])))
        let uncompressed = packet(signature: signature, wirePayload: .uncompressed)

        #expect(digest(received) != digest(recompressed))
        #expect(digest(received) != digest(uncompressed))
        #expect(digest(received) == digest(packet(signature: signature, wirePayload: .compressed(Data([0x01, 0x02, 0x03])))))
    }

    /// Nothing authenticates the encoding of an unsigned payload, so relays
    /// keep treating two encodings of it as one packet.
    @Test func unsignedPacketIsTheSamePacketInAnyEncoding() {
        let plain = packet(signature: nil, wirePayload: .uncompressed)
        let compressed = packet(signature: nil, wirePayload: .compressed(Data([0x01, 0x02, 0x03])))
        let local = packet(signature: nil, wirePayload: nil)

        #expect(digest(plain) == digest(compressed))
        #expect(digest(plain) == digest(local))
    }

    @Test func digestLengthFollowsTheRequestedByteCount() {
        let local = packet(signature: signature, wirePayload: nil)

        #expect(local.relayInvariantDigestHex(bytes: 8).count == 16)
        #expect(local.relayInvariantDigestHex(bytes: 0).isEmpty)
        #expect(local.relayInvariantDigestHex(bytes: 64).count == 64)
    }
}
