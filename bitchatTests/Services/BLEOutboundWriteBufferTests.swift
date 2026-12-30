import Foundation
import Testing
@testable import bitchat

struct BLEOutboundWriteBufferTests {
    @Test
    func stalledLinkDoesNotBlockAnotherPeerOrLosePriorityOnResume() {
        var buffer = BLEOutboundWriteBuffer()
        let media = (0..<80).map { Data([UInt8($0)]) }
        for frame in media {
            _ = buffer.enqueue(data: frame, for: "Charlie", priority: .fileTransfer, capBytes: 80)
        }
        var delivered: [Data] = []
        func drain(_ budget: Int) -> Int {
            let limit = delivered.count + budget
            return buffer.drain(for: "Charlie") { write in
                guard delivered.count < limit else { return false }
                delivered.append(write.data)
                return true
            }
        }
        #expect(drain(0) == 0)
        #expect(drain(41) == 41) // Cross the queue compaction boundary.
        let receipt = Data([0xFF])
        _ = buffer.enqueue(data: receipt, for: "Charlie", priority: .high, capBytes: 80)
        _ = buffer.enqueue(data: receipt, for: "Alpha", priority: .high, capBytes: 80)
        let sentToAlpha = buffer.drain(for: "Alpha") { $0.data == receipt }
        #expect(sentToAlpha == 1)
        for budget in [0, 1, 0, 7, 32] { #expect(drain(budget) == budget) }
        var expected = media
        expected.insert(receipt, at: 41)
        #expect(delivered == expected)
        #expect(buffer.isEmpty)
    }

    @Test
    func enqueueOrdersWritesByPriority() {
        var buffer = BLEOutboundWriteBuffer()
        let peerID = "peer-1"

        _ = buffer.enqueue(
            data: Data(repeating: 0x01, count: 4),
            for: peerID,
            priority: .fileTransfer,
            capBytes: 64
        )
        _ = buffer.enqueue(
            data: Data(repeating: 0x02, count: 4),
            for: peerID,
            priority: .high,
            capBytes: 64
        )
        _ = buffer.enqueue(
            data: Data(repeating: 0x03, count: 4),
            for: peerID,
            priority: .fragment(totalFragments: 2),
            capBytes: 64
        )

        let writes = buffer.takeAll(for: peerID)

        #expect(writes.map { Int($0.data.first ?? 0) } == [0x02, 0x03, 0x01])
    }

    @Test
    func enqueueTrimsLowestPriorityItemsToCap() {
        var buffer = BLEOutboundWriteBuffer()
        let peerID = "peer-1"

        _ = buffer.enqueue(data: Data(repeating: 0x01, count: 8), for: peerID, priority: .low, capBytes: 16)
        _ = buffer.enqueue(data: Data(repeating: 0x02, count: 8), for: peerID, priority: .fileTransfer, capBytes: 16)
        let result = buffer.enqueue(data: Data(repeating: 0x03, count: 8), for: peerID, priority: .high, capBytes: 16)

        if case let .enqueued(trimmedBytes, remainingBytes) = result {
            #expect(trimmedBytes == 8)
            #expect(remainingBytes == 16)
        } else {
            Issue.record("Expected buffered write to trim, not drop as oversized")
        }

        let writes = buffer.takeAll(for: peerID)

        #expect(writes.map { Int($0.data.first ?? 0) } == [0x03, 0x02])
    }

    @Test
    func enqueueRejectsOversizedSingleChunk() {
        var buffer = BLEOutboundWriteBuffer()

        let result = buffer.enqueue(
            data: Data(repeating: 0x01, count: 32),
            for: "peer-1",
            priority: .high,
            capBytes: 16
        )

        if case let .oversized(bytes) = result {
            #expect(bytes == 32)
        } else {
            Issue.record("Expected oversized write to be rejected")
        }

        #expect(buffer.peripheralIDs.isEmpty)
    }

    @Test
    func acceptanceReportsWhenNewLowPriorityWriteIsTrimmed() {
        var buffer = BLEOutboundWriteBuffer()
        let peerID = "peer-1"
        _ = buffer.enqueue(
            data: Data(repeating: 0x01, count: 8),
            for: peerID,
            priority: .high,
            capBytes: 8
        )

        let attempt = buffer.enqueueReportingAcceptance(
            data: Data(repeating: 0x02, count: 8),
            for: peerID,
            priority: .low,
            capBytes: 8
        )

        #expect(!attempt.accepted)
        #expect(buffer.takeAll(for: peerID).compactMap(\.data.first) == [0x01])
    }

    @Test
    func writeWhoseConditionNoLongerHoldsIsDroppedAndFreesItsBytes() {
        final class Switch: @unchecked Sendable { var isOn = true }
        let allowed = Switch()
        var buffer = BLEOutboundWriteBuffer()
        let peerID = "peer-1"
        _ = buffer.enqueue(data: Data([1, 1]), for: peerID, priority: .high, capBytes: 4, onlyIf: { allowed.isOn })
        _ = buffer.enqueue(data: Data([2, 2]), for: peerID, priority: .high, capBytes: 4)

        // A busy link keeps both writes, and the first keeps its condition.
        #expect(buffer.drain(for: peerID) { _ in false } == 0)
        allowed.isOn = false

        // The link is still busy. The first write is dropped all the same,
        // and it is never offered.
        var offered: [Data] = []
        let sent = buffer.drain(for: peerID) { write in
            offered.append(write.data)
            return false
        }
        #expect(sent == 0)
        #expect(offered == [Data([2, 2])])

        // The dropped write no longer counts against the byte cap.
        let attempt = buffer.enqueueReportingAcceptance(
            data: Data([3, 3]),
            for: peerID,
            priority: .low,
            capBytes: 4
        )
        #expect(attempt.accepted)
        #expect(buffer.takeAll(for: peerID).map(\.data) == [Data([2, 2]), Data([3, 3])])
    }

    @Test
    func disconnectDiscardRemovesOnlyThatPeripheralQueue() {
        var buffer = BLEOutboundWriteBuffer()
        _ = buffer.enqueue(data: Data([1]), for: "gone", priority: .high, capBytes: 100)
        _ = buffer.enqueue(data: Data([2]), for: "live", priority: .high, capBytes: 100)

        buffer.discardAll(for: "gone")

        #expect(buffer.takeAll(for: "gone").isEmpty)
        #expect(buffer.takeAll(for: "live").map(\.data) == [Data([2])])
    }
}
