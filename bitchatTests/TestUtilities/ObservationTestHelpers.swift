import Foundation
import Observation

/// Sendable counter for Swift 6-clean `withObservationTracking` `onChange` closures.
final class ObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}
