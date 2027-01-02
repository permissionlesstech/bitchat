import Foundation
import Synchronization

final class BLELogRateLimiter: Sendable {
    private static let maxTrackedKeys = 256
    private let defaultMinimumInterval: TimeInterval
    private let lastLogTimeByKey = Mutex(BoundedCache<String, Date>(capacity: maxTrackedKeys))

    init(defaultMinimumInterval: TimeInterval) {
        self.defaultMinimumInterval = defaultMinimumInterval
    }

    func shouldLog(
        key: String,
        now: Date = Date(),
        minimumInterval: TimeInterval? = nil
    ) -> Bool {
        let interval = minimumInterval ?? defaultMinimumInterval
        return lastLogTimeByKey.withLock { cache in
            if let lastLogTime = cache.value(for: key),
               now.timeIntervalSince(lastLogTime) < interval {
                return false
            }
            cache.set(key, value: now, refreshOrder: true)
            return true
        }
    }

    func removeAll() {
        lastLogTimeByKey.withLock { cache in
            cache.removeAll()
        }
    }
}
