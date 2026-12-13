import Foundation
import Testing
@testable import bitchat

struct BLEOutboundNotificationBufferTests {
    @Test
    func pendingNotificationsRespectTargetsAndSkipDrainedEntries() {
        var buffer = BLEOutboundNotificationBuffer<String>()
        #expect(!buffer.hasPendingNotification { $0 == "Alpha" })

        _ = buffer.enqueue(data: Data([1]), targets: ["Alpha"], capCount: 4)
        #expect(buffer.hasPendingNotification { $0 == "Alpha" })
        #expect(!buffer.hasPendingNotification { $0 == "Bravo" })

        _ = buffer.enqueue(data: Data([2]), targets: nil, capCount: 4)
        _ = buffer.enqueue(data: Data([3]), targets: ["Bravo", "Charlie"], capCount: 4)
        #expect(buffer.hasPendingNotification { $0 == "Delta" })

        // Stop before compaction so both consumed entries remain in storage.
        let sent = buffer.drain { $0.targets != ["Bravo", "Charlie"] }
        #expect(sent == 2)
        #expect(!buffer.hasPendingNotification { $0 == "Alpha" })
        #expect(buffer.hasPendingNotification { $0 == "Charlie" })
    }

    @Test
    func repeatedPauseAndUnsubscribeOnlyDiscardTheDepartingCentralsBacklog() {
        var buffer = BLEOutboundNotificationBuffer<String>()
        let frames = (0..<80).map { Data([UInt8($0)]) }
        for (index, frame) in frames.enumerated() {
            let targets = index.isMultiple(of: 2) ? ["Alpha", "Charlie"] : ["Charlie"]
            _ = buffer.enqueue(data: frame, targets: targets, capCount: frames.count)
        }
        var delivered: [Data] = []
        let first = buffer.drain { item in
            guard delivered.count < 41 else { return false }
            delivered.append(item.data)
            return true
        }
        #expect(first == 41)
        buffer.removeTarget { $0 == "Charlie" }
        for budget in [0, 1, 0, 8, 10] {
            let limit = delivered.count + budget
            let sent = buffer.drain { item in
                guard delivered.count < limit else { return false }
                #expect(item.targets == ["Alpha"])
                delivered.append(item.data)
                return true
            }
            #expect(sent == budget)
        }
        let surviving = stride(from: 42, to: 80, by: 2).map { frames[$0] }
        #expect(delivered == Array(frames.prefix(41)) + surviving)
        #expect(buffer.isEmpty)
    }

    @Test
    func enqueueStoresNotificationsUntilTaken() {
        var buffer = BLEOutboundNotificationBuffer<String>()

        let result = buffer.enqueue(
            data: Data([0x01]),
            targets: ["central-1"],
            capCount: 2
        )

        if case let .enqueued(count) = result {
            #expect(count == 1)
        } else {
            Issue.record("Expected notification to be enqueued")
        }

        let pending = buffer.takeAll()

        #expect(pending.count == 1)
        #expect(pending.first?.data == Data([0x01]))
        #expect(pending.first?.targets == ["central-1"])
        #expect(buffer.isEmpty)
    }

    @Test
    func enqueueRejectsWhenCapIsFull() {
        var buffer = BLEOutboundNotificationBuffer<String>()

        _ = buffer.enqueue(data: Data([0x01]), targets: nil, capCount: 1)
        let result = buffer.enqueue(data: Data([0x02]), targets: nil, capCount: 1)

        if case let .full(count) = result {
            #expect(count == 1)
        } else {
            Issue.record("Expected full notification buffer")
        }

        #expect(buffer.count == 1)
    }

    @Test
    func prependRestoresUnsentNotificationsAheadOfNewerItems() {
        var buffer = BLEOutboundNotificationBuffer<String>()
        let unsent = [
            BLEPendingNotification(data: Data([0x01]), targets: ["old"])
        ]

        _ = buffer.enqueue(data: Data([0x02]), targets: ["new"], capCount: 4)
        buffer.prepend(unsent)

        let pending = buffer.takeAll()

        #expect(pending.map { Int($0.data.first ?? 0) } == [0x01, 0x02])
    }

    @Test
    func removeAllClearsBufferedNotifications() {
        var buffer = BLEOutboundNotificationBuffer<String>()

        _ = buffer.enqueue(data: Data([0x01]), targets: nil, capCount: 4)
        buffer.removeAll()

        #expect(buffer.isEmpty)
    }

    @Test
    func unsubscribeRemovesTargetSpecificCiphertextOnlyForThatCentral() {
        var buffer = BLEOutboundNotificationBuffer<String>()
        _ = buffer.enqueue(data: Data([1]), targets: ["gone"], capCount: 4)
        _ = buffer.enqueue(data: Data([2]), targets: ["gone", "live"], capCount: 4)
        _ = buffer.enqueue(data: Data([3]), targets: nil, capCount: 4)

        buffer.removeTarget { $0 == "gone" }
        let remaining = buffer.takeAll()

        #expect(remaining.map(\.data) == [Data([2]), Data([3])])
        #expect(remaining[0].targets == ["live"])
        #expect(remaining[1].targets == nil)
    }
}
