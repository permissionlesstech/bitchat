import Foundation

/// Times come from `ContinuousClock`, not the wall clock, so a backward
/// wall-clock step (NTP or manual change) cannot suppress logs until wall
/// time catches up.
final class BLELogRateLimiter {
    private static let maxTrackedKeys = 256
    private let defaultMinimumInterval: TimeInterval
    private let lock = NSLock()
    private var lastLogTimeByKey = BoundedCache<String, ContinuousClock.Instant>(capacity: maxTrackedKeys)

    init(defaultMinimumInterval: TimeInterval) {
        self.defaultMinimumInterval = defaultMinimumInterval
    }

    func shouldLog(
        key: String,
        now: ContinuousClock.Instant = ContinuousClock.now,
        minimumInterval: TimeInterval? = nil
    ) -> Bool {
        lock.withLock {
            let interval = Duration.seconds(minimumInterval ?? defaultMinimumInterval)
            if let lastLogTime = lastLogTimeByKey.value(for: key),
               lastLogTime.duration(to: now) < interval {
                return false
            }
            lastLogTimeByKey.set(key, value: now, refreshOrder: true)
            return true
        }
    }
}
