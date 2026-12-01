import Foundation

final class BLELogRateLimiter {
    private static let maxTrackedKeys = 256
    private let defaultMinimumInterval: TimeInterval
    private let lock = NSLock()
    private var lastLogTimeByKey = BoundedCache<String, Date>(capacity: maxTrackedKeys)

    init(defaultMinimumInterval: TimeInterval) {
        self.defaultMinimumInterval = defaultMinimumInterval
    }

    func shouldLog(
        key: String,
        now: Date = Date(),
        minimumInterval: TimeInterval? = nil
    ) -> Bool {
        lock.withLock {
            let interval = minimumInterval ?? defaultMinimumInterval
            if let lastLogTime = lastLogTimeByKey.value(for: key) {
                let elapsed = now.timeIntervalSince(lastLogTime)
                // A backward clock step is negative. Treating that as "too
                // soon" would silence the key until wall time catches up.
                if elapsed >= 0 && elapsed < interval {
                    return false
                }
            }
            lastLogTimeByKey.set(key, value: now, refreshOrder: true)
            return true
        }
    }
}
