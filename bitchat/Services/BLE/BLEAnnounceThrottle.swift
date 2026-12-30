import Foundation
import Synchronization

/// Thread-safe announce admission state.
///
/// Announce requests originate from the Bluetooth delegate queue, the
/// concurrent message queue, and the maintenance timer. Keeping the timestamp
/// behind a lock makes admission and maintenance snapshots atomic when those
/// request sources race.
final class BLEAnnounceThrottle: Sendable {
    private let lastSent: Mutex<Date>
    private let normalMinimumInterval: TimeInterval
    private let forcedMinimumInterval: TimeInterval

    init(
        lastSent: Date = .distantPast,
        normalMinimumInterval: TimeInterval = TransportConfig.bleAnnounceMinInterval,
        forcedMinimumInterval: TimeInterval = TransportConfig.bleForceAnnounceMinIntervalSeconds
    ) {
        self.lastSent = Mutex(lastSent)
        self.normalMinimumInterval = normalMinimumInterval
        self.forcedMinimumInterval = forcedMinimumInterval
    }

    func elapsed(since now: Date) -> TimeInterval {
        lastSent.withLock { now.timeIntervalSince($0) }
    }

    func shouldSend(force: Bool, now: Date) -> Bool {
        let minimumInterval = force ? forcedMinimumInterval : normalMinimumInterval
        return lastSent.withLock { lastSent in
            guard now.timeIntervalSince(lastSent) >= minimumInterval else {
                return false
            }

            lastSent = now
            return true
        }
    }

    /// Forgets the last-sent timestamp. A panic rotation calls this so the
    /// new identity's first announce cannot be swallowed by the old
    /// identity's throttle debt — otherwise a panic within the forced
    /// minimum interval of the last announce leaves the rotated identity
    /// invisible until the next maintenance cycle.
    func reset() {
        lastSent.withLock { $0 = .distantPast }
    }
}
