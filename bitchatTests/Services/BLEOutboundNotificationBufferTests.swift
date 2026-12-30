import Foundation
import Testing
@testable import bitchat

struct BLEOutboundNotificationBufferTests {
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
    func notificationKeepsItsConditionThroughOverflowAndTheLossOfATarget() {
        final class Switch: @unchecked Sendable { var isOn = true }
        let allowed = Switch()
        let later = Date().addingTimeInterval(60)
        var buffer = BLEOutboundNotificationBuffer<String>()
        _ = buffer.enqueue(data: Data([1]), targets: ["gone", "live"], capCount: 1, onlyIf: { allowed.isOn })
        // The ring is full, so these two wait in the overflow backlog.
        buffer.enqueueOverflow(
            data: Data([2]),
            targets: ["gone", "live"],
            expiresAt: later,
            maxOverflowCount: 4,
            onlyIf: { allowed.isOn }
        )
        buffer.enqueueOverflow(data: Data([3]), targets: ["live"], expiresAt: later, maxOverflowCount: 4)

        // Both rebuild a waiting notification.
        buffer.removeTarget { $0 == "gone" }
        #expect(buffer.drain { _ in false } == 0)
        allowed.isOn = false

        var offered: [Data] = []
        while !buffer.isEmpty {
            buffer.promoteOverflow(capCount: 1)
            buffer.drain { notification in
                offered.append(notification.data)
                return true
            }
        }

        #expect(offered == [Data([3])])
    }

    // MARK: - One drain through a queue of dropped notifications

    private final class Permission: @unchecked Sendable { var holds = true }

    private static let start = Date(timeIntervalSince1970: 1_000)

    /// A buffer whose queue is full of notifications that wait on
    /// `permission`, with `backlog` behind them in overflow.
    private static func bufferWithAFullQueue(
        of capCount: Int,
        waitingOn permission: Permission,
        backlog: [Data],
        backlogExpiresAt: Date = start.addingTimeInterval(60)
    ) -> BLEOutboundNotificationBuffer<String> {
        var buffer = BLEOutboundNotificationBuffer<String>()
        for _ in 0..<capCount {
            _ = buffer.enqueue(data: Data([0]), targets: nil, capCount: capCount, onlyIf: { permission.holds })
        }
        for data in backlog {
            buffer.enqueueOverflow(
                data: data,
                targets: nil,
                expiresAt: backlogExpiresAt,
                maxOverflowCount: backlog.count,
                now: start
            )
        }
        return buffer
    }

    /// CoreBluetooth says that it is ready again only after it has refused a
    /// notification. A drain that drops the whole queue was refused nothing,
    /// so what waits behind the queue has to leave in the same drain.
    @Test(arguments: [(TransportConfig.blePendingNotificationsCapCount, 1), (2, 5)])
    func backlogBehindAQueueOfDroppedNotificationsIsSentInTheSameDrain(capCount: Int, backlogCount: Int) {
        let permission = Permission()
        let backlog = (1...backlogCount).map { Data([UInt8($0)]) }
        var buffer = Self.bufferWithAFullQueue(of: capCount, waitingOn: permission, backlog: backlog)
        permission.holds = false

        var offered: [Data] = []
        let sent = buffer.drainPromotingOverflow(capCount: capCount, now: Self.start) { notification in
            offered.append(notification.data)
            return true
        }

        #expect(offered == backlog)
        #expect(sent == backlogCount)
        #expect(buffer.isEmpty)
    }

    /// The notification behind the dropped queue is offered, so a busy
    /// Bluetooth refuses it and then owes the report that it is ready.
    @Test
    func bluetoothThatIsStillBusyIsAskedOnceAfterTheQueueIsDropped() {
        let permission = Permission()
        let backlog = [Data([1]), Data([2]), Data([3])]
        var buffer = Self.bufferWithAFullQueue(of: 2, waitingOn: permission, backlog: backlog)
        permission.holds = false

        var refused: [Data] = []
        let sent = buffer.drainPromotingOverflow(capCount: 2, now: Self.start) { notification in
            refused.append(notification.data)
            return false
        }

        #expect(refused == [Data([1])])
        #expect(sent == 0)
        #expect(buffer.count == 2)
        #expect(buffer.overflowCount == 1)

        var offered: [Data] = []
        buffer.drainPromotingOverflow(capCount: 2, now: Self.start) { notification in
            offered.append(notification.data)
            return true
        }
        #expect(offered == backlog)
        #expect(buffer.isEmpty)
    }

    @Test
    func drainEndsWhenTheBacklogBehindADroppedQueueHasExpired() {
        let permission = Permission()
        var buffer = Self.bufferWithAFullQueue(
            of: 2,
            waitingOn: permission,
            backlog: [Data([1]), Data([2])],
            backlogExpiresAt: Self.start.addingTimeInterval(1)
        )
        permission.holds = false

        var offered: [Data] = []
        let sent = buffer.drainPromotingOverflow(capCount: 2, now: Self.start.addingTimeInterval(2)) { notification in
            offered.append(notification.data)
            return true
        }

        #expect(offered.isEmpty)
        #expect(sent == 0)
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
