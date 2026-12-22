import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLEFragmentAssemblyBufferTests {
    @Test
    func appendCompletesOutOfOrderFragments() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let original = makePacket(payload: makePayload(count: 512))
        let fragmentPackets = try makeFragments(for: original, chunkSize: 128, fragmentID: Data(repeating: 0x01, count: 8))
        let headers = try fragmentPackets.reversed().map { try #require(BLEFragmentHeader(packet: $0)) }
        var result: BLEFragmentAssemblyBuffer.AppendResult?

        for header in headers {
            result = buffer.append(header, maxInFlightAssemblies: 8)
        }

        if case let .complete(header, reassembledData, started) = result {
            #expect(header.total == fragmentPackets.count)
            #expect(!started)
            #expect(BinaryProtocol.decode(reassembledData)?.payload == original.payload)
        } else {
            Issue.record("Expected final fragment to complete reassembly")
        }
    }

    @Test
    func appendDuplicateFragmentDoesNotCompleteEarly() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let original = makePacket(payload: makePayload(count: 384))
        let fragmentPackets = try makeFragments(for: original, chunkSize: 128, fragmentID: Data(repeating: 0x02, count: 8))
        let first = try #require(BLEFragmentHeader(packet: fragmentPackets[0]))
        let second = try #require(BLEFragmentHeader(packet: fragmentPackets[1]))

        if case let .stored(_, started) = buffer.append(first, maxInFlightAssemblies: 8) {
            #expect(started)
        } else {
            Issue.record("Expected first fragment to be stored")
        }

        if case .stored = buffer.append(first, maxInFlightAssemblies: 8) {
            // Duplicate should keep the existing chunk and not increase completion count.
        } else {
            Issue.record("Expected duplicate fragment to remain incomplete")
        }

        if case .stored = buffer.append(second, maxInFlightAssemblies: 8) {
            // Still missing at least one fragment.
        } else {
            Issue.record("Expected assembly to remain incomplete")
        }
    }

    @Test
    func appendEvictsOldestAssemblyWhenCapIsReached() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let oldPacket = makePacket(payload: makePayload(count: 256, seed: 1), timestamp: 1)
        let newPacket = makePacket(payload: makePayload(count: 256, seed: 2), timestamp: 2)
        let oldFragments = try makeFragments(for: oldPacket, chunkSize: 128, fragmentID: Data(repeating: 0x03, count: 8))
        let newFragments = try makeFragments(for: newPacket, chunkSize: 128, fragmentID: Data(repeating: 0x04, count: 8))
        let oldFirst = try #require(BLEFragmentHeader(packet: oldFragments[0]))
        let oldSecond = try #require(BLEFragmentHeader(packet: oldFragments[1]))
        let newFirst = try #require(BLEFragmentHeader(packet: newFragments[0]))
        let newSecond = try #require(BLEFragmentHeader(packet: newFragments[1]))

        _ = buffer.append(oldFirst, maxInFlightAssemblies: 1, now: Date(timeIntervalSince1970: 1))
        _ = buffer.append(newFirst, maxInFlightAssemblies: 1, now: Date(timeIntervalSince1970: 2))

        if case let .stored(_, started) = buffer.append(oldSecond, maxInFlightAssemblies: 1) {
            #expect(started)
        } else {
            Issue.record("Expected evicted assembly to restart when old fragment arrives")
        }

        if case let .stored(_, started) = buffer.append(newSecond, maxInFlightAssemblies: 1) {
            #expect(started)
        } else {
            Issue.record("Expected new assembly to restart after old one consumed the only slot")
        }
    }

    @Test
    func evictionPrefersStalledAssemblyOverOlderActiveTransfer() throws {
        let activeID = Data(repeating: 0x31, count: 8)
        let stalledID = Data(repeating: 0x32, count: 8)
        let newcomerID = Data(repeating: 0x33, count: 8)

        // Count-cap pressure: active transfer started at t=0 and progressed at
        // t=35; stalled stream started later at t=20 and never progressed.
        var countBuffer = BLEFragmentAssemblyBuffer()
        _ = countBuffer.append(
            try makeFragmentHeader(fragmentID: activeID, index: 0, total: 3, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data([0x01])),
            maxInFlightAssemblies: 2,
            now: Date(timeIntervalSince1970: 0)
        )
        _ = countBuffer.append(
            try makeFragmentHeader(fragmentID: stalledID, index: 0, total: 2, fragmentData: Data([0xAA])),
            maxInFlightAssemblies: 2,
            now: Date(timeIntervalSince1970: 20)
        )
        _ = countBuffer.append(
            try makeFragmentHeader(fragmentID: activeID, index: 1, total: 3, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data([0x02])),
            maxInFlightAssemblies: 2,
            now: Date(timeIntervalSince1970: 35)
        )
        _ = countBuffer.append(
            try makeFragmentHeader(fragmentID: newcomerID, index: 0, total: 2, fragmentData: Data([0xBB])),
            maxInFlightAssemblies: 2,
            now: Date(timeIntervalSince1970: 36)
        )

        if case let .complete(_, data, started) = countBuffer.append(
            try makeFragmentHeader(fragmentID: activeID, index: 2, total: 3, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data([0x03])),
            maxInFlightAssemblies: 2,
            now: Date(timeIntervalSince1970: 37)
        ) {
            #expect(!started)
            #expect(data == Data([0x01, 0x02, 0x03]))
        } else {
            Issue.record("Expected active transfer to outlive younger stalled assembly under count cap")
        }
        if case let .stored(_, started) = countBuffer.append(
            try makeFragmentHeader(fragmentID: stalledID, index: 1, total: 2, fragmentData: Data([0xAC])),
            maxInFlightAssemblies: 2,
            now: Date(timeIntervalSince1970: 38)
        ) {
            #expect(started)
        } else {
            Issue.record("Expected stalled assembly to have been evicted")
        }

        // Byte-cap pressure: same ordering protects the active transfer when
        // `maxTotalBufferedBytes` evicts.
        var byteBuffer = BLEFragmentAssemblyBuffer()
        _ = byteBuffer.append(
            try makeFragmentHeader(fragmentID: activeID, index: 0, total: 3, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data(repeating: 0x01, count: 16)),
            maxInFlightAssemblies: 8,
            maxTotalBufferedBytes: 64,
            now: Date(timeIntervalSince1970: 0)
        )
        _ = byteBuffer.append(
            try makeFragmentHeader(fragmentID: stalledID, index: 0, total: 2, fragmentData: Data(repeating: 0xAA, count: 16)),
            maxInFlightAssemblies: 8,
            maxTotalBufferedBytes: 64,
            now: Date(timeIntervalSince1970: 20)
        )
        _ = byteBuffer.append(
            try makeFragmentHeader(fragmentID: activeID, index: 1, total: 3, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data(repeating: 0x02, count: 16)),
            maxInFlightAssemblies: 8,
            maxTotalBufferedBytes: 64,
            now: Date(timeIntervalSince1970: 35)
        )
        _ = byteBuffer.append(
            try makeFragmentHeader(fragmentID: newcomerID, index: 0, total: 2, fragmentData: Data(repeating: 0xBB, count: 24)),
            maxInFlightAssemblies: 8,
            maxTotalBufferedBytes: 64,
            now: Date(timeIntervalSince1970: 36)
        )

        if case let .complete(_, data, started) = byteBuffer.append(
            try makeFragmentHeader(fragmentID: activeID, index: 2, total: 3, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data(repeating: 0x03, count: 16)),
            maxInFlightAssemblies: 8,
            maxTotalBufferedBytes: 64,
            now: Date(timeIntervalSince1970: 37)
        ) {
            #expect(!started)
            #expect(data.count == 48)
        } else {
            Issue.record("Expected active transfer to outlive younger stalled assembly under byte cap")
        }
    }

    @Test
    func oversizedFirstFragmentDoesNotEvictAnotherAssembly() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let keptID = Data(repeating: 0x21, count: 8)
        let limit = PacketPayloadLimits.maxFrameBytes(forType: MessageType.message.rawValue)

        _ = buffer.append(try makeFragmentHeader(fragmentID: keptID, index: 0, total: 2, fragmentData: Data([0x01])), maxInFlightAssemblies: 1)
        let oversized = try makeFragmentHeader(
            fragmentID: Data(repeating: 0x22, count: 8),
            index: 0,
            total: 2,
            fragmentData: Data(repeating: 0x02, count: limit + 1)
        )
        guard case .oversized = buffer.append(oversized, maxInFlightAssemblies: 1) else {
            Issue.record("Expected the oversized first fragment to be rejected")
            return
        }

        let rest = try makeFragmentHeader(fragmentID: keptID, index: 1, total: 2, fragmentData: Data([0x03]))
        if case let .complete(_, data, started) = buffer.append(rest, maxInFlightAssemblies: 1) {
            #expect(data == Data([0x01, 0x03]))
            #expect(!started)
        } else {
            Issue.record("Expected the earlier assembly to still complete")
        }
    }

    @Test
    func oversizedFirstFragmentPastByteCapDoesNotEvictAnotherAssembly() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let keptID = Data(repeating: 0x23, count: 8)
        let keptFirst = try makeFragmentHeader(fragmentID: keptID, index: 0, total: 2, fragmentData: Data(repeating: 0x01, count: 16))
        let pastByteCap = try makeFragmentHeader(fragmentID: Data(repeating: 0x24, count: 8), index: 0, total: 2, fragmentData: Data(repeating: 0x02, count: 65))
        let keptSecond = try makeFragmentHeader(fragmentID: keptID, index: 1, total: 2, fragmentData: Data(repeating: 0x03, count: 16))

        _ = buffer.append(keptFirst, maxInFlightAssemblies: 1, maxTotalBufferedBytes: 64)
        if case let .oversized(_, projectedSize, reportedLimit) = buffer.append(pastByteCap, maxInFlightAssemblies: 1, maxTotalBufferedBytes: 64) {
            #expect(projectedSize == 65)
            #expect(reportedLimit == 64)
        } else {
            Issue.record("Expected first fragment exceeding maxTotalBufferedBytes to be rejected")
        }
        #expect(buffer.totalBufferedBytes == 16)

        if case let .complete(_, data, started) = buffer.append(keptSecond, maxInFlightAssemblies: 1, maxTotalBufferedBytes: 64) {
            #expect(data.count == 32)
            #expect(!started)
        } else {
            Issue.record("Expected earlier assembly to survive byte-cap rejection and complete")
        }
    }

    @Test
    func singleFragmentCompletionDoesNotEvictAnotherAssembly() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let keptID = Data(repeating: 0x25, count: 8)
        let keptFirst = try makeFragmentHeader(fragmentID: keptID, index: 0, total: 2, fragmentData: Data([0x01, 0x02]))
        let single = try makeFragmentHeader(fragmentID: Data(repeating: 0x26, count: 8), index: 0, total: 1, fragmentData: Data([0xAA]))
        let keptSecond = try makeFragmentHeader(fragmentID: keptID, index: 1, total: 2, fragmentData: Data([0x03, 0x04]))

        _ = buffer.append(keptFirst, maxInFlightAssemblies: 1)
        if case let .complete(_, data, started) = buffer.append(single, maxInFlightAssemblies: 1) {
            #expect(data == Data([0xAA]))
            #expect(started)
        } else {
            Issue.record("Expected single-fragment stream to complete immediately")
        }
        #expect(buffer.totalBufferedBytes == 2)

        if case let .complete(_, data, started) = buffer.append(keptSecond, maxInFlightAssemblies: 1) {
            #expect(data == Data([0x01, 0x02, 0x03, 0x04]))
            #expect(!started)
        } else {
            Issue.record("Expected earlier assembly to survive single-fragment completion")
        }
    }

    @Test
    func appendOversizedSubsequentFragmentRejectsWithoutEvictingAssembly() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x05, count: 8)
        let limit = PacketPayloadLimits.maxFrameBytes(forType: MessageType.message.rawValue)
        let first = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data(repeating: 0x01, count: limit - 1)
        )))
        let oversized = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x02, 0x03])
        )))
        let honestSecond = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x04])
        )))

        _ = buffer.append(first, maxInFlightAssemblies: 8)
        let result = buffer.append(oversized, maxInFlightAssemblies: 8)

        if case let .oversized(_, projectedSize, reportedLimit) = result {
            #expect(projectedSize == limit + 1)
            #expect(reportedLimit == limit)
        } else {
            Issue.record("Expected oversized subsequent fragment to be rejected")
        }

        if case let .complete(_, data, started) = buffer.append(honestSecond, maxInFlightAssemblies: 8) {
            #expect(!started)
            #expect(data.count == limit)
            #expect(data.last == 0x04)
        } else {
            Issue.record("Expected honest second fragment to complete preserved assembly")
        }
    }

    @Test
    func redeliveredIndexNearTheLimitDoesNotEvictTheAssembly() throws {
        // Fragments bypass dedup and sync re-serves held indexes, so a
        // duplicate must keep its index's first-received bytes, not count them twice.
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x06, count: 8)
        let limit = PacketPayloadLimits.maxFrameBytes(forType: MessageType.message.rawValue)
        func fragment(_ index: Int, bytes: Int) throws -> BLEFragmentHeader {
            try #require(BLEFragmentHeader(packet: makeFragmentPacket(
                fragmentID: fragmentID,
                index: index,
                total: 3,
                originalType: MessageType.message.rawValue,
                fragmentData: Data(repeating: UInt8(index + 1), count: bytes)
            )))
        }
        let large = try fragment(0, bytes: limit - 2)

        _ = buffer.append(large, maxInFlightAssemblies: 8)
        _ = buffer.append(try fragment(1, bytes: 1), maxInFlightAssemblies: 8)
        guard case .stored = buffer.append(large, maxInFlightAssemblies: 8) else {
            Issue.record("Expected a re-delivered index to keep the assembly")
            return
        }

        if case let .complete(_, data, _) = buffer.append(try fragment(2, bytes: 1), maxInFlightAssemblies: 8) {
            #expect(data.count == limit)
        } else {
            Issue.record("Expected the assembly to complete at its limit")
        }
    }

    @Test
    func assemblyIsHeldToTheFrameItsClaimedTypeCanFill() throws {
        // Not a flat 1 MiB for every type: an assembly claiming a
        // link-scale or message-scale type is cut off just past the largest
        // frame that type could still decode from.
        let claims: [(type: MessageType, id: UInt8)] = [(.fragment, 0x30), (.announce, 0x40), (.message, 0x50)]
        for claim in claims {
            var buffer = BLEFragmentAssemblyBuffer()
            let limit = PacketPayloadLimits.maxFrameBytes(forType: claim.type.rawValue)
            #expect(limit < FileTransferLimits.maxPayloadBytes / 4)

            let atLimit = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
                fragmentID: Data(repeating: claim.id, count: 8),
                index: 0,
                total: 1,
                originalType: claim.type.rawValue,
                fragmentData: Data(repeating: 0x01, count: limit)
            )))
            if case let .complete(_, data, _) = buffer.append(atLimit, maxInFlightAssemblies: 8) {
                #expect(data.count == limit)
            } else {
                Issue.record("Expected a \(claim.type.description) assembly at its frame ceiling to complete")
            }

            let pastLimit = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
                fragmentID: Data(repeating: claim.id + 1, count: 8),
                index: 0,
                total: 1,
                originalType: claim.type.rawValue,
                fragmentData: Data(repeating: 0x01, count: limit + 1)
            )))
            if case let .oversized(_, _, reportedLimit) = buffer.append(pastLimit, maxInFlightAssemblies: 8) {
                #expect(reportedLimit == limit)
            } else {
                Issue.record("Expected a \(claim.type.description) assembly past its frame ceiling to be rejected")
            }
        }
    }

    @Test
    func encryptedPrivateFileAssemblyGetsFramedFileHeadroom() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x15, count: 8)
        let first = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.noiseEncrypted.rawValue,
            fragmentData: Data(repeating: 0x01, count: FileTransferLimits.maxPayloadBytes)
        )))
        let second = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.noiseEncrypted.rawValue,
            fragmentData: Data([0x02])
        )))

        _ = buffer.append(first, maxInFlightAssemblies: 8)
        let result = buffer.append(second, maxInFlightAssemblies: 8)

        if case let .complete(_, data, _) = result {
            #expect(data.count == FileTransferLimits.maxPayloadBytes + 1)
        } else {
            Issue.record("Expected encrypted private-file assembly to use framed-file limit")
        }
    }

    @Test
    func removeExpiredDropsOldAssemblies() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let packet = makePacket(payload: makePayload(count: 256))
        let fragments = try makeFragments(for: packet, chunkSize: 128, fragmentID: Data(repeating: 0x06, count: 8))
        let first = try #require(BLEFragmentHeader(packet: fragments[0]))
        let second = try #require(BLEFragmentHeader(packet: fragments[1]))

        _ = buffer.append(first, maxInFlightAssemblies: 8, now: Date(timeIntervalSince1970: 1))
        #expect(buffer.removeExpired(before: Date(timeIntervalSince1970: 2)) == 1)

        if case let .stored(_, started) = buffer.append(second, maxInFlightAssemblies: 8) {
            #expect(started)
        } else {
            Issue.record("Expected expired assembly to be gone")
        }
    }

    @Test
    func removeExpiredKeepsAnAssemblyThatIsStillReceivingFragments() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x16, count: 8)
        let first = try makeFragmentHeader(
            fragmentID: fragmentID,
            index: 0,
            total: 3,
            originalType: MessageType.fileTransfer.rawValue,
            fragmentData: Data([0x01])
        )
        let second = try makeFragmentHeader(
            fragmentID: fragmentID,
            index: 1,
            total: 3,
            originalType: MessageType.fileTransfer.rawValue,
            fragmentData: Data([0x02])
        )

        _ = buffer.append(first, maxInFlightAssemblies: 8, now: Date(timeIntervalSince1970: 0))
        _ = buffer.append(second, maxInFlightAssemblies: 8, now: Date(timeIntervalSince1970: 40))
        #expect(buffer.removeExpired(before: Date(timeIntervalSince1970: 30)) == 0)
        #expect(buffer.removeExpired(before: Date(timeIntervalSince1970: 41)) == 1)
    }

    @Test
    func removeExpiredDropsTrickledAssemblyPastMaxLifetime() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x17, count: 8)

        _ = buffer.append(
            try makeFragmentHeader(fragmentID: fragmentID, index: 0, total: 100, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data([0x01, 0x02])),
            maxInFlightAssemblies: 8,
            now: Date(timeIntervalSince1970: 0)
        )
        _ = buffer.append(
            try makeFragmentHeader(fragmentID: fragmentID, index: 1, total: 100, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data([0x03, 0x04])),
            maxInFlightAssemblies: 8,
            now: Date(timeIntervalSince1970: 295)
        )

        // Within both the 30s idle window and 300s max-lifetime window at t=300.
        #expect(buffer.removeExpired(
            before: Date(timeIntervalSince1970: 270),
            startedBefore: Date(timeIntervalSince1970: 0)
        ) == 0)
        #expect(buffer.totalBufferedBytes == 4)

        // Another trickled chunk at t=305 refreshes `lastFragmentAt`, yet once
        // `startedBefore` advances past `timestamp` (0 < 6) the assembly expires.
        _ = buffer.append(
            try makeFragmentHeader(fragmentID: fragmentID, index: 2, total: 100, originalType: MessageType.fileTransfer.rawValue, fragmentData: Data([0x05])),
            maxInFlightAssemblies: 8,
            now: Date(timeIntervalSince1970: 305)
        )
        #expect(buffer.removeExpired(
            before: Date(timeIntervalSince1970: 280),
            startedBefore: Date(timeIntervalSince1970: 6)
        ) == 1)
        #expect(buffer.isEmpty)
        #expect(buffer.totalBufferedBytes == 0)
        #expect(buffer.stalledBroadcastFragmentIDs(
            stalledAfter: 5,
            retryAfter: 10,
            now: Date(timeIntervalSince1970: 320)
        ).isEmpty)
    }

    @Test
    func stalledBroadcastAssemblyReportsFragmentIDOnceUntilRetryLapses() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data((1...8).map { UInt8($0) })
        let packet = makePacket(payload: makePayload(count: 256))
        let fragments = try makeFragments(for: packet, chunkSize: 128, fragmentID: fragmentID)
        let first = try #require(BLEFragmentHeader(packet: fragments[0]))

        let t0 = Date(timeIntervalSince1970: 100)
        _ = buffer.append(first, maxInFlightAssemblies: 8, now: t0)

        // Not yet stalled.
        let early = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(4))
        #expect(early.isEmpty)

        // Stalled: reported once, big-endian stream ID.
        let stalled = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(6))
        #expect(stalled == [fragmentID])

        // Within the retry window: not re-reported.
        let repeated = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(8))
        #expect(repeated.isEmpty)

        // After the retry window it is requested again.
        let retried = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(17))
        #expect(retried == [fragmentID])
    }

    @Test
    func newFragmentResetsStallClockAndCompletionStopsRequests() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data((10...17).map { UInt8($0) })
        let packet = makePacket(payload: makePayload(count: 384))
        let fragments = try makeFragments(for: packet, chunkSize: 128, fragmentID: fragmentID)
        let headers = try fragments.map { try #require(BLEFragmentHeader(packet: $0)) }
        #expect(headers.count >= 3)

        let t0 = Date(timeIntervalSince1970: 100)
        _ = buffer.append(headers[0], maxInFlightAssemblies: 8, now: t0)
        // A fragment arriving at t0+4 resets the stall clock.
        _ = buffer.append(headers[1], maxInFlightAssemblies: 8, now: t0.addingTimeInterval(4))
        let afterProgress = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(6))
        #expect(afterProgress.isEmpty)

        // Completion removes the assembly entirely.
        var result: BLEFragmentAssemblyBuffer.AppendResult?
        for header in headers.dropFirst(2) {
            result = buffer.append(header, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(5))
        }
        guard case .complete = result else {
            Issue.record("Expected assembly to complete")
            return
        }
        let afterCompletion = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(60))
        #expect(afterCompletion.isEmpty)
    }

    @Test
    func duplicateFragmentsDoNotResetStallClock() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data((20...27).map { UInt8($0) })
        let packet = makePacket(payload: makePayload(count: 256))
        let fragments = try makeFragments(for: packet, chunkSize: 128, fragmentID: fragmentID)
        let first = try #require(BLEFragmentHeader(packet: fragments[0]))

        let t0 = Date(timeIntervalSince1970: 100)
        _ = buffer.append(first, maxInFlightAssemblies: 8, now: t0)

        // Relay duplicates of the same index arrive every few seconds; they
        // bring no new data, so they must not keep the stream "fresh".
        _ = buffer.append(first, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(3))
        _ = buffer.append(first, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(5))

        let stalled = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(6))
        #expect(stalled == [fragmentID])
    }

    @Test
    func overflowStalledStreamsRotateAcrossPasses() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let cap = RequestSyncPacket.maxFragmentIdFilterCount
        let streamCount = cap + 10
        let t0 = Date(timeIntervalSince1970: 100)

        // Incomplete broadcast assemblies with staggered last-fragment times
        // (stream 0 is the oldest stall).
        var ids: [Data] = []
        for i in 0..<streamCount {
            let fragmentID = Data([0xAB, 0, 0, 0, 0, 0, UInt8(i >> 8), UInt8(i & 0xFF)])
            ids.append(fragmentID)
            let header = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
                fragmentID: fragmentID,
                index: 0,
                total: 2,
                originalType: MessageType.message.rawValue,
                fragmentData: Data([0x01])
            )))
            _ = buffer.append(header, maxInFlightAssemblies: streamCount, now: t0.addingTimeInterval(Double(i)))
        }

        // All streams are stalled; only the cap's worth (oldest first) is
        // requested and rate-limited, the overflow stays eligible.
        let firstPassAt = t0.addingTimeInterval(Double(streamCount) + 5)
        let firstPass = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 60, now: firstPassAt)
        #expect(firstPass == Array(ids.prefix(cap)))

        // Next pass picks up exactly the overflow streams.
        let secondPass = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 60, now: firstPassAt.addingTimeInterval(1))
        #expect(secondPass == Array(ids.suffix(streamCount - cap)))

        // Nothing left until a retry window lapses.
        let thirdPass = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 60, now: firstPassAt.addingTimeInterval(2))
        #expect(thirdPass.isEmpty)
    }

    @Test
    func directedAssembliesAreNeverReportedAsStalled() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragment = makeFragmentPacket(
            fragmentID: Data(repeating: 0x0A, count: 8),
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01]),
            recipientID: Data(hexString: "0102030405060708")
        )
        let header = try #require(BLEFragmentHeader(packet: fragment))

        let t0 = Date(timeIntervalSince1970: 100)
        _ = buffer.append(header, maxInFlightAssemblies: 8, now: t0)
        let stalled = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(60))
        #expect(stalled.isEmpty)
    }

    @Test
    func stalledBroadcastRequestSyncAssembliesAreNotReportedForResync() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragment = makeFragmentPacket(
            fragmentID: Data(repeating: 0x0C, count: 8),
            index: 0,
            total: 2,
            originalType: MessageType.requestSync.rawValue,
            fragmentData: Data([0x01])
        )
        let header = try #require(BLEFragmentHeader(packet: fragment))

        let t0 = Date(timeIntervalSince1970: 100)
        _ = buffer.append(header, maxInFlightAssemblies: 8, now: t0)
        let stalled = buffer.stalledBroadcastFragmentIDs(stalledAfter: 5, retryAfter: 10, now: t0.addingTimeInterval(60))
        #expect(stalled.isEmpty)
    }

    private func makePacket(payload: Data, timestamp: UInt64 = 0x0102030405) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77]),
            recipientID: nil,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: 3
        )
    }

    private func makePayload(count: Int, seed: UInt64 = 0x1234ABCD) -> Data {
        var state = seed
        return Data((0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 32)
        })
    }

    private func makeFragments(for packet: BitchatPacket, chunkSize: Int, fragmentID: Data) throws -> [BitchatPacket] {
        let fullData = try #require(packet.toBinaryData(padding: false))
        let chunks = stride(from: 0, to: fullData.count, by: chunkSize).map { offset in
            Data(fullData[offset..<min(offset + chunkSize, fullData.count)])
        }

        return chunks.enumerated().map { index, chunk in
            makeFragmentPacket(
                fragmentID: fragmentID,
                index: index,
                total: chunks.count,
                originalType: packet.type,
                fragmentData: chunk,
                senderID: packet.senderID,
                recipientID: packet.recipientID,
                timestamp: packet.timestamp
            )
        }
    }

    private func makeFragmentHeader(
        fragmentID: Data,
        index: Int,
        total: Int,
        originalType: UInt8 = MessageType.message.rawValue,
        fragmentData: Data
    ) throws -> BLEFragmentHeader {
        try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: index,
            total: total,
            originalType: originalType,
            fragmentData: fragmentData
        )))
    }

    private func makeFragmentPacket(
        fragmentID: Data,
        index: Int,
        total: Int,
        originalType: UInt8,
        fragmentData: Data,
        senderID: Data = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77]),
        recipientID: Data? = nil,
        timestamp: UInt64 = 0x0102030405
    ) -> BitchatPacket {
        var payload = Data()
        payload.append(fragmentID)
        payload.append(contentsOf: withUnsafeBytes(of: UInt16(index).bigEndian) { Data($0) })
        payload.append(contentsOf: withUnsafeBytes(of: UInt16(total).bigEndian) { Data($0) })
        payload.append(originalType)
        payload.append(fragmentData)

        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: 3
        )
    }

    @Test
    func mismatchedTotalOrOriginalTypeIsRejectedWithoutEvictingAssembly() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let original = makePacket(payload: makePayload(count: 256))
        let fragmentID = Data(repeating: 0x0B, count: 8)
        let packets = try makeFragments(for: original, chunkSize: 128, fragmentID: fragmentID)
        let headers = try packets.map { try #require(BLEFragmentHeader(packet: $0)) }
        #expect(headers.count >= 2)

        // Start a legitimate multi-fragment assembly with fragment 0.
        if case let .stored(_, started) = buffer.append(headers[0], maxInFlightAssemblies: 8) {
            #expect(started)
        } else {
            Issue.record("Expected first fragment to start assembly")
        }

        // Spoofed fragment with total = 1 must NOT trigger premature completion or evict.
        let spoofedTotal = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 1,
            originalType: original.type,
            fragmentData: Data([0xFF])
        )))
        if case let .mismatched(_, expectedTotal, expectedType) = buffer.append(spoofedTotal, maxInFlightAssemblies: 8) {
            #expect(expectedTotal == headers.count)
            #expect(expectedType == original.type)
        } else {
            Issue.record("Expected mismatched total fragment to be rejected")
        }

        // Spoofed fragment claiming a different originalType must NOT downgrade limit or evict.
        let spoofedType = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: headers.count,
            originalType: MessageType.announce.rawValue,
            fragmentData: Data([0xEE])
        )))
        if case let .mismatched(_, expectedTotal, expectedType) = buffer.append(spoofedType, maxInFlightAssemblies: 8) {
            #expect(expectedTotal == headers.count)
            #expect(expectedType == original.type)
        } else {
            Issue.record("Expected mismatched originalType fragment to be rejected")
        }

        // Remaining legitimate fragments still complete the original packet intact.
        var finalResult: BLEFragmentAssemblyBuffer.AppendResult?
        for header in headers.dropFirst() {
            finalResult = buffer.append(header, maxInFlightAssemblies: 8)
        }
        if case let .complete(_, reassembled, _) = finalResult {
            #expect(BinaryProtocol.decode(reassembled)?.payload == original.payload)
        } else {
            Issue.record("Expected original assembly to survive mismatched fragments and complete")
        }
    }

    @Test
    func headerClearsRSRResponderWhenPacketIsNotRSR() throws {
        let responder = PeerID(str: "1122334455667788")
        let packet = makeFragmentPacket(
            fragmentID: Data(repeating: 0x21, count: 8),
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0xAA])
        )
        let header = try #require(BLEFragmentHeader(packet: packet, rsrResponder: responder))
        #expect(header.isRSR == false)
        #expect(header.rsrResponder == nil)
        #expect(header.rsrResponders.isEmpty)
    }

    @Test
    func firstWinsChunkStoragePreventsUnboundDuplicateFromOverwritingBoundRSRChunk() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x22, count: 8)
        let responder = PeerID(str: "1122334455667788")
        var boundFirstPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01, 0x02])
        )
        boundFirstPacket.isRSR = true
        let boundFirst = try #require(BLEFragmentHeader(packet: boundFirstPacket, rsrResponder: responder))

        // Attacker on an unbound link sends a conflicting, different-length
        // index-0 duplicate before the bound responder finishes index 1.
        var forgedFirstPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0xFF, 0xEE, 0xDD, 0xCC])
        )
        forgedFirstPacket.isRSR = true
        let forgedFirst = try #require(BLEFragmentHeader(packet: forgedFirstPacket, rsrResponder: nil))

        var secondPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x03, 0x04])
        )
        secondPacket.isRSR = true
        let second = try #require(BLEFragmentHeader(packet: secondPacket, rsrResponder: responder))

        _ = buffer.append(boundFirst, maxInFlightAssemblies: 8)
        #expect(buffer.totalBufferedBytes == 2)
        _ = buffer.append(forgedFirst, maxInFlightAssemblies: 8)
        #expect(buffer.totalBufferedBytes == 2)
        let result = buffer.append(second, maxInFlightAssemblies: 8)
        #expect(buffer.totalBufferedBytes == 0)

        if case let .complete(header, reassembled, _) = result {
            #expect(reassembled == Data([0x01, 0x02, 0x03, 0x04]))
            #expect(header.isRSR == true)
            #expect(header.rsrResponder == responder)
            #expect(header.rsrResponders == [responder])
        } else {
            Issue.record("Expected assembly to complete with first-wins bytes intact")
        }
    }

    @Test
    func identicalBoundRSRDuplicateAttachesResponderToExistingChunk() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x24, count: 8)
        let responder = PeerID(str: "1122334455667788")

        let liveFirst = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01, 0x02])
        )))
        var rsrFirstPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01, 0x02])
        )
        rsrFirstPacket.isRSR = true
        let rsrFirst = try #require(BLEFragmentHeader(packet: rsrFirstPacket, rsrResponder: responder))

        var secondPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x03, 0x04])
        )
        secondPacket.isRSR = true
        let second = try #require(BLEFragmentHeader(packet: secondPacket, rsrResponder: responder))

        _ = buffer.append(liveFirst, maxInFlightAssemblies: 8)
        _ = buffer.append(rsrFirst, maxInFlightAssemblies: 8)
        let result = buffer.append(second, maxInFlightAssemblies: 8)

        if case let .complete(header, reassembled, _) = result {
            #expect(reassembled == Data([0x01, 0x02, 0x03, 0x04]))
            #expect(header.isRSR == true)
            #expect(header.rsrResponder == responder)
            #expect(header.rsrResponders == [responder])
        } else {
            Issue.record("Expected identical bound RSR redelivery to attach responder")
        }
    }

    @Test
    func boundRSRChunkAtNonZeroIndexCannotPromoteUnboundChunkZero() throws {
        let responder = PeerID(str: "1122334455667788")

        for (caseIndex, forgedIsRSR) in [false, true].enumerated() {
            for reverseOrder in [false, true] {
                var buffer = BLEFragmentAssemblyBuffer()
                let idByte = UInt8(0x25 + caseIndex * 2 + (reverseOrder ? 1 : 0))
                let fragmentID = Data(repeating: idByte, count: 8)

                // Unbound chunk 0 (non-RSR or unbound RSR with rsrResponder == nil).
                var forgedFirstPacket = makeFragmentPacket(
                    fragmentID: fragmentID,
                    index: 0,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    fragmentData: Data([0xDE, 0xAD])
                )
                forgedFirstPacket.isRSR = forgedIsRSR
                let forgedFirst = try #require(BLEFragmentHeader(packet: forgedFirstPacket, rsrResponder: nil))

                // Bound responder's honest chunk 0 (conflicting) and chunk 1 with isRSR = true.
                var honestFirstPacket = makeFragmentPacket(
                    fragmentID: fragmentID,
                    index: 0,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    fragmentData: Data([0x01, 0x02])
                )
                honestFirstPacket.isRSR = true
                let honestFirst = try #require(BLEFragmentHeader(packet: honestFirstPacket, rsrResponder: responder))

                var honestSecondPacket = makeFragmentPacket(
                    fragmentID: fragmentID,
                    index: 1,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    fragmentData: Data([0x03, 0x04])
                )
                honestSecondPacket.isRSR = true
                let honestSecond = try #require(BLEFragmentHeader(packet: honestSecondPacket, rsrResponder: responder))

                let result: BLEFragmentAssemblyBuffer.AppendResult
                if reverseOrder {
                    // Reverse arrival order: bound RSR chunk 1 arrives first, then unbound chunk 0 completes.
                    _ = buffer.append(honestSecond, maxInFlightAssemblies: 8)
                    result = buffer.append(forgedFirst, maxInFlightAssemblies: 8)
                } else {
                    // Forward arrival order: unbound chunk 0 pre-planted before bound RSR chunk 0 + chunk 1.
                    _ = buffer.append(forgedFirst, maxInFlightAssemblies: 8)
                    _ = buffer.append(honestFirst, maxInFlightAssemblies: 8)
                    result = buffer.append(honestSecond, maxInFlightAssemblies: 8)
                }

                if case let .complete(header, reassembled, _) = result {
                    #expect(reassembled == Data([0xDE, 0xAD, 0x03, 0x04]))
                    #expect(header.isRSR == forgedIsRSR)
                    #expect(header.rsrResponder == nil)
                    #expect(header.rsrResponders.isEmpty)
                } else {
                    Issue.record("Expected non-zero RSR chunk to leave unbound chunk 0 without a bound responder")
                }
            }
        }
    }

    @Test
    func oneByteBoundRSRChunkZeroCannotPromoteUnboundChunkOne() throws {
        let responder = PeerID(str: "1122334455667788")

        for (caseIndex, chunk1IsRSR) in [false, true].enumerated() {
            for reverseOrder in [false, true] {
                var buffer = BLEFragmentAssemblyBuffer()
                let idByte = UInt8(0x2A + caseIndex * 2 + (reverseOrder ? 1 : 0))
                let fragmentID = Data(repeating: idByte, count: 8)

                var boundChunk0Packet = makeFragmentPacket(
                    fragmentID: fragmentID,
                    index: 0,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    fragmentData: Data([0x01])
                )
                boundChunk0Packet.isRSR = true
                let boundChunk0 = try #require(BLEFragmentHeader(packet: boundChunk0Packet, rsrResponder: responder))

                var unboundChunk1Packet = makeFragmentPacket(
                    fragmentID: fragmentID,
                    index: 1,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    fragmentData: Data([0x02, 0x03, 0x04])
                )
                unboundChunk1Packet.isRSR = chunk1IsRSR
                let unboundChunk1 = try #require(BLEFragmentHeader(packet: unboundChunk1Packet, rsrResponder: nil))

                let result: BLEFragmentAssemblyBuffer.AppendResult
                if reverseOrder {
                    _ = buffer.append(unboundChunk1, maxInFlightAssemblies: 8)
                    result = buffer.append(boundChunk0, maxInFlightAssemblies: 8)
                } else {
                    _ = buffer.append(boundChunk0, maxInFlightAssemblies: 8)
                    result = buffer.append(unboundChunk1, maxInFlightAssemblies: 8)
                }

                if case let .complete(header, reassembled, _) = result {
                    #expect(reassembled == Data([0x01, 0x02, 0x03, 0x04]))
                    #expect(header.isRSR == chunk1IsRSR)
                    #expect(header.rsrResponder == nil)
                    #expect(header.rsrResponders.isEmpty)
                } else {
                    Issue.record("Expected 1-byte bound RSR chunk 0 + unbound chunk 1 not to attach a bound responder")
                }
            }
        }
    }

    @Test
    func cooperativeMultiPeerBoundRSRRecordsAllContributingResponders() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x2F, count: 8)
        let responderA = PeerID(str: "1122334455667788")
        let responderB = PeerID(str: "8877665544332211")

        var firstPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01, 0x02])
        )
        firstPacket.isRSR = true
        let first = try #require(BLEFragmentHeader(packet: firstPacket, rsrResponder: responderA))

        var secondPacket = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x03, 0x04])
        )
        secondPacket.isRSR = true
        let second = try #require(BLEFragmentHeader(packet: secondPacket, rsrResponder: responderB))

        _ = buffer.append(first, maxInFlightAssemblies: 8)
        let result = buffer.append(second, maxInFlightAssemblies: 8)

        if case let .complete(header, reassembled, _) = result {
            #expect(reassembled == Data([0x01, 0x02, 0x03, 0x04]))
            #expect(header.isRSR == true)
            #expect(header.rsrResponder == responderA)
            #expect(header.rsrResponders == [responderA, responderB])
        } else {
            Issue.record("Expected cooperative multi-peer bound RSR assembly to record all responders")
        }
    }

    @Test
    func matchingBoundRSRRedeliveryFromNewResponderRefreshesStaleBoundResponder() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x2A, count: 8)
        let departedResponder = PeerID(str: "1122334455667788")
        let activeResponder = PeerID(str: "8877665544332211")

        var chunk0Packet = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01, 0x02])
        )
        chunk0Packet.isRSR = true
        let initialChunk0 = try #require(BLEFragmentHeader(packet: chunk0Packet, rsrResponder: departedResponder))
        let reservedChunk0 = try #require(BLEFragmentHeader(packet: chunk0Packet, rsrResponder: activeResponder))

        var conflictingChunk0Packet = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0xEE, 0xFF])
        )
        conflictingChunk0Packet.isRSR = true
        let conflictingChunk0 = try #require(BLEFragmentHeader(packet: conflictingChunk0Packet, rsrResponder: activeResponder))

        var chunk1Packet = makeFragmentPacket(
            fragmentID: fragmentID,
            index: 1,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x03, 0x04])
        )
        chunk1Packet.isRSR = true
        let chunk1 = try #require(BLEFragmentHeader(packet: chunk1Packet, rsrResponder: activeResponder))

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(45)
        _ = buffer.append(initialChunk0, maxInFlightAssemblies: 8, now: t0)
        // Conflicting bytes from a second bound responder must never overwrite first-wins bytes or responder.
        _ = buffer.append(conflictingChunk0, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(5))
        // Byte-identical redelivery from the new responder refreshes chunk 0's responder and `lastFragmentAt`
        // so periodic 30s cleanup (`cutoff = t1 - 30 = t0 + 15`) does not evict the assembly before chunk 1 arrives.
        _ = buffer.append(reservedChunk0, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(25))
        #expect(buffer.removeExpired(before: t1.addingTimeInterval(-30)) == 0)
        let result = buffer.append(chunk1, maxInFlightAssemblies: 8, now: t1)

        if case let .complete(header, reassembled, _) = result {
            #expect(reassembled == Data([0x01, 0x02, 0x03, 0x04]))
            #expect(header.isRSR == true)
            #expect(header.rsrResponders == [activeResponder])
            #expect(header.assemblyStartedAt == t0)
        } else {
            Issue.record("Expected byte-matching bound RSR redelivery to refresh responder and survive 30s cleanup")
        }

        // Negative control: non-upgrading duplicates (conflicting bytes, non-RSR duplicate, or repeat from the
        // same bound responder) must NOT advance `lastFragmentAt` or pin an incomplete assembly past 30s.
        var nonPinningBuffer = BLEFragmentAssemblyBuffer()
        let nonRSRDuplicate = try #require(BLEFragmentHeader(packet: makeFragmentPacket(
            fragmentID: fragmentID,
            index: 0,
            total: 2,
            originalType: MessageType.message.rawValue,
            fragmentData: Data([0x01, 0x02])
        )))
        _ = nonPinningBuffer.append(reservedChunk0, maxInFlightAssemblies: 8, now: t0)
        _ = nonPinningBuffer.append(conflictingChunk0, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(20))
        _ = nonPinningBuffer.append(nonRSRDuplicate, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(22))
        _ = nonPinningBuffer.append(reservedChunk0, maxInFlightAssemblies: 8, now: t0.addingTimeInterval(25))
        #expect(nonPinningBuffer.removeExpired(before: t0.addingTimeInterval(15)) == 1)
        #expect(nonPinningBuffer.isEmpty)
    }
}
