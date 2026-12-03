//
// VoicePacketBoundsTests.swift
// bitchatTests
//
// Regression tests for #10-L15:
// - ADTSFramer 13-bit ADTS frame length guard (`aacFrame.count + 7 <= 8191` / `0x1FFF`)
// - VoiceBurstPacket exact control-frame payload lengths (`.start`, `.end`, `.canceled`)
//   and per-frame 13-bit ADTS payload bound (`<= 8184` bytes).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("Voice Packet & ADTS Bounds (#10-L15)")
struct VoicePacketBoundsTests {
    private let burstID = Data((0..<VoiceBurstPacket.burstIDSize).map { UInt8($0 + 0x10) })
    private let groupID = Data((0..<VoiceBurstPacket.groupIDSize).map { UInt8($0 + 0xA0) })

    @Test("ADTSFramer accepts max 8,184-byte payload (8,191 total) and skips >= 8,185-byte or empty payloads without 13-bit wraparound")
    func adtsFramerEnforces13BitLengthGuard() {
        #expect(ADTSFramer.maxADTSFrameBytes == 8_191)
        #expect(ADTSFramer.maxAACFramePayloadBytes == 8_184)

        // Exact 13-bit ceiling: 8,184 payload + 7 header = 8,191 (0x1FFF -> all 13 length bits set to 1).
        let maxPayload = Data(repeating: 0x5A, count: ADTSFramer.maxAACFramePayloadBytes)
        let maxFramed = ADTSFramer.frame(maxPayload)
        #expect(maxFramed.count == 8_191)
        let decodedLength = (Int(maxFramed[3] & 0x03) << 11)
            | (Int(maxFramed[4]) << 3)
            | Int((maxFramed[5] >> 5) & 0x07)
        #expect(decodedLength == 0x1FFF)
        #expect(Data(maxFramed.dropFirst(ADTSFramer.headerSize)) == maxPayload)

        // One byte over ceiling (8,185 + 7 = 8,192 -> would wrap 13-bit field to 0!) MUST be rejected.
        let overByOne = Data(repeating: 0x7B, count: ADTSFramer.maxAACFramePayloadBytes + 1)
        #expect(ADTSFramer.frame(overByOne).isEmpty)
        #expect(ADTSFramer.frame(Data(repeating: 0x99, count: 16_384)).isEmpty)
        #expect(ADTSFramer.frame(Data()).isEmpty)

        // Batch `appendFrame` preserves already-buffered valid ADTS frames untouched when skipping bad frames.
        let validSmall = Data(repeating: 0x33, count: 120)
        var batch = Data()
        #expect(ADTSFramer.appendFrame(validSmall, to: &batch))
        let snapshotAfterValid = batch
        #expect(!ADTSFramer.appendFrame(overByOne, to: &batch))
        #expect(!ADTSFramer.appendFrame(Data(), to: &batch))
        #expect(batch == snapshotAfterValid)
        #expect(ADTSFramer.appendFrame(maxPayload, to: &batch))
        #expect(batch.count == snapshotAfterValid.count + 8_191)
    }

    @Test("VoiceBurstPacket rejects trailing or truncated bytes on .start, .end, and .canceled control frames")
    func voiceBurstPacketEnforcesExactControlFramePayloadLengths() throws {
        for scopedGroupID in [nil, groupID] {
            // 1. `.start`: valid has exact 1-byte codec payload; 0 bytes or >= 2 bytes MUST fail.
            let validStart = try #require(
                VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: scopedGroupID)
            )
            let encodedStart = validStart.encode()
            #expect(VoiceBurstPacket.decode(encodedStart) == validStart)

            // Truncated `.start` (0 payload bytes)
            let emptyStart = Data(encodedStart.dropLast(1))
            #expect(VoiceBurstPacket.decode(emptyStart) == nil)

            // Trailing byte(s) on `.start`
            var startPlusOne = encodedStart
            startPlusOne.append(0x00)
            #expect(VoiceBurstPacket.decode(startPlusOne) == nil)

            var startPlusMany = encodedStart
            startPlusMany.append(contentsOf: [0x01, 0x02, 0x03])
            #expect(VoiceBurstPacket.decode(startPlusMany) == nil)

            // Resliced Data with non-zero startIndex and trailing byte on `.start`
            var prefixedStart = Data([0xEE, 0xFF])
            prefixedStart.append(startPlusOne)
            #expect(VoiceBurstPacket.decode(prefixedStart.dropFirst(2)) == nil)

            // 2. `.end`: valid has exact 6-byte payload; < 6 bytes or > 6 bytes MUST fail.
            let validEnd = try #require(
                VoiceBurstPacket(
                    burstID: burstID,
                    seq: 9,
                    kind: .end(totalDataPackets: 8, durationMs: 512),
                    groupID: scopedGroupID
                )
            )
            let encodedEnd = validEnd.encode()
            #expect(VoiceBurstPacket.decode(encodedEnd) == validEnd)

            // Truncated `.end` (5 payload bytes)
            #expect(VoiceBurstPacket.decode(Data(encodedEnd.dropLast(1))) == nil)

            // Trailing byte(s) on `.end`
            var endPlusOne = encodedEnd
            endPlusOne.append(0xAA)
            #expect(VoiceBurstPacket.decode(endPlusOne) == nil)

            // 3. `.canceled`: valid has exact 0-byte payload; >= 1 trailing byte MUST fail.
            let validCanceled = try #require(
                VoiceBurstPacket(burstID: burstID, seq: 4, kind: .canceled, groupID: scopedGroupID)
            )
            let encodedCanceled = validCanceled.encode()
            #expect(VoiceBurstPacket.decode(encodedCanceled) == validCanceled)

            var canceledPlusOne = encodedCanceled
            canceledPlusOne.append(0x00)
            #expect(VoiceBurstPacket.decode(canceledPlusOne) == nil)
        }
    }

    @Test("VoiceBurstPacket enforces 8,184-byte per-frame ceiling in both init and wire decode")
    func voiceBurstPacketEnforcesMaxFrameBytes() throws {
        let maxValidFrame = Data(repeating: 0x44, count: VoiceBurstPacket.maxFrameBytes)
        let packetAtCeiling = try #require(
            VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([maxValidFrame]))
        )
        let decodedAtCeiling = try #require(VoiceBurstPacket.decode(packetAtCeiling.encode()))
        #expect(decodedAtCeiling == packetAtCeiling)

        // Construction rejects > 8,184-byte frame.
        let oversizedFrame = Data(repeating: 0x44, count: VoiceBurstPacket.maxFrameBytes + 1)
        #expect(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([oversizedFrame])) == nil)

        // Raw wire decode also rejects > 8,184-byte frame length.
        var rawOversized = Data()
        rawOversized.append(burstID)
        rawOversized.appendBigEndian(UInt16(1))
        rawOversized.append(0x00) // data packet flags
        rawOversized.appendBigEndian(UInt16(oversizedFrame.count))
        rawOversized.append(oversizedFrame)
        #expect(VoiceBurstPacket.decode(rawOversized) == nil)
    }
}
