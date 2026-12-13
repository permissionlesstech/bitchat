import Foundation

struct BLEPendingNotification<Target> {
    let data: Data
    let targets: [Target]?
}

struct BLEOutboundNotificationBuffer<Target> {
    enum EnqueueResult {
        case enqueued(count: Int)
        case full(count: Int)
    }

    private var notifications: [BLEPendingNotification<Target>] = []
    private var head: Int = 0

    var count: Int {
        notifications.count &- head
    }

    var isEmpty: Bool {
        head >= notifications.count
    }

    /// A queued broadcast must precede the next notification to every central.
    func hasPendingNotification(for matches: (Target) -> Bool) -> Bool {
        notifications[head...].contains { notification in
            guard let targets = notification.targets else { return true }
            return targets.contains(where: matches)
        }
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

    mutating func removeAll() {
        notifications.removeAll()
        head = 0
    }

    mutating func enqueue(data: Data, targets: [Target]?, capCount: Int) -> EnqueueResult {
        guard count < capCount else {
            return .full(count: count)
        }

        notifications.append(BLEPendingNotification(data: data, targets: targets))
        return .enqueued(count: count)
    }

    /// Pops and delivers pending notifications from `head` in O(sent) without
    /// copying/prepending the unsent tail when CoreBluetooth backpressures.
    @discardableResult
    mutating func drain(while send: (BLEPendingNotification<Target>) -> Bool) -> Int {
        var sent = 0
        while head < notifications.count {
            let item = notifications[head]
            guard send(item) else { break }
            head &+= 1
            sent &+= 1
        }
        compactIfNeeded()
        return sent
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
        guard !isEmpty else { return }
        notifications = notifications[head...].compactMap { notification in
            guard let targets = notification.targets else { return notification }
            let remaining = targets.filter { !matches($0) }
            guard !remaining.isEmpty else { return nil }
            return BLEPendingNotification(data: notification.data, targets: remaining)
        }
        head = 0
    }
}
