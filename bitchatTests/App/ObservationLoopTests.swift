import BitFoundation
import Foundation
import Observation
import Testing
@testable import bitchat

/// `withObservationTracking` reports one change and then stops. These tests
/// change a store twice, because an observer that does not register again
/// still handles the first change.
@MainActor
@Suite("Observation loop")
struct ObservationLoopTests {

    @Observable
    @MainActor
    final class Source {
        var value = 0
        var other = 0
    }

    @MainActor
    final class Observer {
        let source: Source
        private(set) var seen: [Int] = []

        init(source: Source, onChange: (@MainActor @Sendable () -> Void)? = nil) {
            self.source = source
            observeChanges(for: self) { observer in
                _ = observer.source.value
            } onChange: { observer in
                observer.seen.append(observer.source.value)
                onChange?()
            }
        }
    }

    @Test func reportsEveryLaterChangeWithTheStoredValue() async {
        let source = Source()
        let observer = Observer(source: source)

        for value in 1...3 {
            source.value = value
            await TestHelpers.waitForMainQueueTurn()
        }

        #expect(observer.seen == [1, 2, 3])
    }

    @Test func mergesChangesInOneTurnAndIgnoresUntrackedProperties() async {
        let source = Source()
        let observer = Observer(source: source)

        source.other = 1
        await TestHelpers.waitForMainQueueTurn()
        #expect(observer.seen.isEmpty)

        source.value = 1
        source.value = 2
        await TestHelpers.waitForMainQueueTurn()
        #expect(observer.seen == [2])
    }

    @Test func doesNotKeepTheOwnerAliveAndStopsWithIt() async {
        let source = Source()
        let calls = ObservationCounter()
        weak var releasedObserver: Observer?
        do {
            let observer = Observer(source: source) { calls.increment() }
            releasedObserver = observer
            source.value = 1
            await TestHelpers.waitForMainQueueTurn()
            #expect(calls.value == 1)
            withExtendedLifetime(observer) {}
        }
        #expect(releasedObserver == nil)

        source.value = 2
        await TestHelpers.waitForMainQueueTurn()
        #expect(calls.value == 1)
    }
}
