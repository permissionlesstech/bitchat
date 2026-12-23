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

/// Counts invalidations before the mutating call returns, so tests can
/// check for side effects without waiting for another main-actor turn.
@MainActor
final class SyncObservationCounter {
    private var cancelled = false
    private let track: @MainActor () -> Void
    private(set) var count = 0

    init(_ track: @escaping @MainActor () -> Void) {
        self.track = track
        arm()
    }

    func reset() {
        count = 0
    }

    func cancel() {
        cancelled = true
    }

    private func arm() {
        guard !cancelled else { return }
        withObservationTracking {
            track()
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                self.count += 1
                self.arm()
            }
        }
    }
}
