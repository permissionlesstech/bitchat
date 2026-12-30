import Foundation

struct BLEPendingNotification<Target> {
    let data: Data
    let targets: [Target]?
    var onlyIf: BLEOutboundCondition? = nil
}

struct BLEOutboundNotificationBuffer<Target> {
    enum EnqueueResult {
        case enqueued(count: Int)
        case full(count: Int)
    }

    private struct OverflowNotification {
        let notification: BLEPendingNotification<Target>
        let expiresAt: Date
    }

    private var notifications: [BLEPendingNotification<Target>] = []
    private var head: Int = 0
    private var overflow: [OverflowNotification] = []
    private var overflowHead: Int = 0

    var count: Int {
        notifications.count &- head
    }

    var overflowCount: Int {
        overflow.count &- overflowHead
    }

    var isEmpty: Bool {
        head >= notifications.count && overflowHead >= overflow.count
    }

    private mutating func compactIfNeeded() {
        guard head > 0 else { return }
        if head >= notifications.count {
            notifications.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 32 && head &* 2 >= notifications.count {
            notifications.removeFirst(head)
            head = 0
        }
    }

    private mutating func compactOverflowIfNeeded() {
        guard overflowHead > 0 else { return }
        if overflowHead >= overflow.count {
            overflow.removeAll(keepingCapacity: true)
            overflowHead = 0
        } else if overflowHead >= 32 && overflowHead &* 2 >= overflow.count {
            overflow.removeFirst(overflowHead)
            overflowHead = 0
        }
    }

    mutating func removeAll() {
        notifications.removeAll()
        head = 0
        overflow.removeAll()
        overflowHead = 0
    }

    mutating func enqueue(
        data: Data,
        targets: [Target]?,
        capCount: Int,
        onlyIf: BLEOutboundCondition? = nil
    ) -> EnqueueResult {
        guard count < capCount else {
            return .full(count: count)
        }

        notifications.append(BLEPendingNotification(data: data, targets: targets, onlyIf: onlyIf))
        return .enqueued(count: count)
    }

    /// Admits an overflow notification to the bounded readiness-driven FIFO
    /// backlog instead of spawning per-packet retry polling timers.
    @discardableResult
    mutating func enqueueOverflow(
        data: Data,
        targets: [Target]?,
        expiresAt: Date,
        maxOverflowCount: Int,
        now: Date = Date(),
        onlyIf: BLEOutboundCondition? = nil
    ) -> Bool {
        pruneExpiredOverflow(now: now)
        guard overflowCount < maxOverflowCount else {
            return false
        }
        overflow.append(
            OverflowNotification(
                notification: BLEPendingNotification(data: data, targets: targets, onlyIf: onlyIf),
                expiresAt: expiresAt
            )
        )
        return true
    }

    /// Promotes unexpired overflow entries into the primary queue whenever
    /// CoreBluetooth readiness frees space.
    @discardableResult
    mutating func promoteOverflow(capCount: Int, now: Date = Date()) -> Int {
        var promoted = 0
        while count < capCount && overflowHead < overflow.count {
            let entry = overflow[overflowHead]
            overflowHead &+= 1
            guard entry.expiresAt > now else { continue }
            notifications.append(entry.notification)
            promoted &+= 1
        }
        compactOverflowIfNeeded()
        return promoted
    }

    private mutating func pruneExpiredOverflow(now: Date) {
        while overflowHead < overflow.count && overflow[overflowHead].expiresAt <= now {
            overflowHead &+= 1
        }
        compactOverflowIfNeeded()
    }

    /// Pops and delivers pending notifications from `head` in O(sent) without
    /// copying/prepending the unsent tail when CoreBluetooth backpressures. A
    /// notification whose condition no longer holds is dropped and never
    /// offered to `send`. Returns the number `send` took: 0 when `send`
    /// refused the first one, and also when every one was dropped.
    @discardableResult
    mutating func drain(while send: (BLEPendingNotification<Target>) -> Bool) -> Int {
        var sent = 0
        while head < notifications.count {
            let item = notifications[head]
            if item.onlyIf?() != false {
                guard send(item) else { break }
                sent &+= 1
            }
            head &+= 1
        }
        compactIfNeeded()
        return sent
    }

    /// Gives Bluetooth what waits here: the queue, then the overflow backlog
    /// as the queue makes room for it, until `send` refuses a notification.
    /// Returns the number of notifications `send` took.
    ///
    /// A round that only dropped notifications is not a refusal. CoreBluetooth
    /// reports that it is ready again only after it has refused an update, so
    /// the backlog behind a dropped queue is offered in the same call.
    @discardableResult
    mutating func drainPromotingOverflow(
        capCount: Int,
        now: Date = Date(),
        while send: (BLEPendingNotification<Target>) -> Bool
    ) -> Int {
        var totalSent = 0
        while true {
            promoteOverflow(capCount: capCount, now: now)
            totalSent &+= drain(while: send)
            // Something is left in the queue only when `send` refused it. An
            // empty queue takes at least one entry from the backlog in the
            // next round, so the rounds end.
            guard count == 0, overflowCount > 0, capCount > 0 else { break }
        }
        promoteOverflow(capCount: capCount, now: now)
        return totalSent
    }

    mutating func takeAll() -> [BLEPendingNotification<Target>] {
        guard !isEmpty else { return [] }
        let pending = head == 0 ? notifications : Array(notifications[head...])
        notifications.removeAll(keepingCapacity: true)
        head = 0
        return pending
    }

    mutating func prepend(_ pending: [BLEPendingNotification<Target>]) {
        guard !pending.isEmpty else { return }
        if head > 0 {
            notifications.removeFirst(head)
            head = 0
        }
        notifications.insert(contentsOf: pending, at: 0)
    }

    /// Removes a disconnected target from target-specific retries. Broadcast
    /// entries (`targets == nil`) remain valid for the surviving subscriber
    /// set; an entry with no targets left is discarded entirely.
    mutating func removeTarget(where matches: (Target) -> Bool) {
        if head < notifications.count {
            notifications = notifications[head...].compactMap { notification in
                guard let targets = notification.targets else { return notification }
                let remaining = targets.filter { !matches($0) }
                guard !remaining.isEmpty else { return nil }
                return BLEPendingNotification(
                    data: notification.data,
                    targets: remaining,
                    onlyIf: notification.onlyIf
                )
            }
            head = 0
        }
        if overflowHead < overflow.count {
            overflow = overflow[overflowHead...].compactMap { entry in
                guard let targets = entry.notification.targets else { return entry }
                let remaining = targets.filter { !matches($0) }
                guard !remaining.isEmpty else { return nil }
                return OverflowNotification(
                    notification: BLEPendingNotification(
                        data: entry.notification.data,
                        targets: remaining,
                        onlyIf: entry.notification.onlyIf
                    ),
                    expiresAt: entry.expiresAt
                )
            }
            overflowHead = 0
        }
    }
}
