//
// BitchatPacketSigningPreimageTests.swift
// BitFoundationTests
//

import Foundation
import Testing
@testable import BitFoundation

struct BitchatPacketSigningPreimageTests {
    @Test("signingPreimagesForVerification matches single and dual-preimage block boundaries")
    func signingPreimagesAcrossBlockBoundaries() {
        let sender = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        var sawSinglePreimage = false
        var sawDualPreimage = false

        // Deterministic incompressible payload generator so BinaryProtocol does not shrink frames
        // away from the 241...255 / 497...511 / 753...767 padding boundaries.
        func incompressiblePayload(_ count: Int) -> Data {
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            var bytes = [UInt8]()
            bytes.reserveCapacity(count)
            for _ in 0..<count {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                bytes.append(UInt8(truncatingIfNeeded: state >> 56))
            }
            return Data(bytes)
        }

        for payloadLen in [0, 32, 128, 220, 225, 230, 235, 240, 480, 490, 500, 740, 750, 1000, 1015, 2030, 2100] {
            let packet = BitchatPacket(
                type: 0x02,
                senderID: sender,
                recipientID: nil,
                timestamp: 1_700_000_000_000,
                payload: incompressiblePayload(payloadLen),
                signature: Data(repeating: 0x11, count: 64),
                ttl: 5
            )
            let expectedPrimary = packet.toBinaryDataForSigning()
            let preimages = packet.signingPreimagesForVerification()

            #expect(expectedPrimary != nil)
            #expect(!preimages.isEmpty)
            #expect(preimages.first == expectedPrimary)

            if preimages.count == 1 {
                sawSinglePreimage = true
            } else {
                #expect(preimages.count == 2)
                #expect(preimages[0] != preimages[1])
                sawDualPreimage = true
            }
        }

        #expect(sawSinglePreimage)
        #expect(sawDualPreimage)
    }
}
