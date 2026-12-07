//
// PeerCapabilitiesTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
@testable import BitFoundation

struct PeerCapabilitiesTests {
    @Test
    func encodingIsMinimalAndRoundTrips() {
        #expect(PeerCapabilities([]).encoded() == Data([0x00]))
        #expect(PeerCapabilities.prekeys.encoded() == Data([0x01]))
        #expect(PeerCapabilities.meshDiagnostics.encoded() == Data([0x40]))
        #expect(PeerCapabilities.privateMedia.encoded() == Data([0x00, 0x01]))

        #expect(
            PeerCapabilities.privateMediaReceipts.encoded()
                == Data([0x00, 0x02])
        )
        #expect(
            PeerCapabilities.nonDestructiveNoiseReplacement.encoded()
                == Data([0x00, 0x04])
        )

        #expect(PeerCapabilities.uwbRanging.encoded() == Data([0x00, 0x08]))
        #expect(PeerCapabilities.loraBridge.encoded() == Data([0x00, 0x10]))
        #expect(PeerCapabilities.privateMessageComposeTime.rawValue == 1 << 13)
        #expect(PeerCapabilities.privateMessageComposeTime.encoded() == Data([0x00, 0x20]))

        let all: PeerCapabilities = [
            .prekeys,
            .wifiBulk,
            .gateway,
            .groups,
            .board,
            .vouch,
            .meshDiagnostics,
            .privateMedia,
            .privateMediaReceipts,
            .nonDestructiveNoiseReplacement,
            .uwbRanging,
            .loraBridge,
            .privateMessageComposeTime
        ]
        #expect(PeerCapabilities(encoded: all.encoded()) == all)
        #expect(
            PeerCapabilities(encoded: PeerCapabilities.privateMessageComposeTime.encoded())
                == .privateMessageComposeTime
        )
        #expect(PeerCapabilities(encoded: PeerCapabilities.uwbRanging.encoded()) == .uwbRanging)
        #expect(PeerCapabilities(encoded: PeerCapabilities.loraBridge.encoded()) == .loraBridge)
        #expect(PeerCapabilities(encoded: PeerCapabilities([]).encoded()) == [])
    }

    @Test
    func decodingToleratesUnknownBitsAndOversizedFields() {
        // Unknown bits survive a round-trip untouched.
        let unknown = PeerCapabilities(encoded: Data([0xFF, 0xFF]))
        #expect(unknown.rawValue == 0xFFFF)
        #expect(unknown.contains(.gateway))

        // Fields longer than 8 bytes keep the low 64 bits and ignore the rest.
        let oversized = Data([0x01] + [UInt8](repeating: 0x00, count: 7) + [0xAA, 0xBB])
        #expect(PeerCapabilities(encoded: oversized) == .prekeys)

        // Empty value decodes to no capabilities.
        #expect(PeerCapabilities(encoded: Data()) == [])
    }
}
