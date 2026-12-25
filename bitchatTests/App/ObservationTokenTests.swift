//
// ObservationTokenTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Observation
import Testing
@testable import bitchat

@Observable
@MainActor
private final class SampleObservableBox {
    var count = 0
    var label = "initial"
}

@Suite("ObservationToken")
@MainActor
struct ObservationTokenTests {

    @Test("tracks repeated mutations and stops after cancel()")
    func tracksRepeatedMutationsAndStopsOnCancel() async {
        let model = SampleObservableBox()
        var observedCounts: [Int] = []

        let token = ObservationToken.observe {
            _ = model.count
        } onChange: {
            observedCounts.append(model.count)
        }

        model.count = 1
        #expect(await TestHelpers.waitUntil { observedCounts == [1] })

        model.count = 2
        #expect(await TestHelpers.waitUntil { observedCounts == [1, 2] })

        token.cancel()
        model.count = 3
        await TestHelpers.waitForMainQueueTurn()
        #expect(observedCounts == [1, 2])
    }

    @Test("stops automatically when token is deallocated")
    func stopsWhenDeallocated() async {
        let model = SampleObservableBox()
        var callCount = 0

        var token: ObservationToken? = ObservationToken.observe {
            _ = model.count
        } onChange: {
            callCount += 1
        }
        _ = token

        model.count = 1
        #expect(await TestHelpers.waitUntil { callCount == 1 })

        token = nil
        model.count = 2
        await TestHelpers.waitForMainQueueTurn()
        #expect(callCount == 1)
    }

    @Test("value overload deduplicates equal values and skips initial read")
    func valueOverloadDeduplicatesAndSkipsInitial() async {
        let model = SampleObservableBox()
        var received: [String] = []

        var tokens = Set<ObservationToken>()
        ObservationToken.observe({ model.label }) { value in
            received.append(value)
        }
        .store(in: &tokens)

        await TestHelpers.waitForMainQueueTurn()
        #expect(received.isEmpty)

        // `@Observable` reports nothing for an equal write. A value that changes
        // and returns in one turn is reported, so it reaches the Equatable check.
        model.label = "temporary"
        model.label = "initial"
        await TestHelpers.waitForMainQueueTurn()
        #expect(received.isEmpty)

        model.label = "updated"
        #expect(await TestHelpers.waitUntil { received == ["updated"] })

        model.label = "updated"
        await TestHelpers.waitForMainQueueTurn()
        #expect(received == ["updated"])

        model.label = "final"
        #expect(await TestHelpers.waitUntil { received == ["updated", "final"] })
        tokens.removeAll()
    }

    @Test("publisher replays current value, forwards mutations, and stops on cancel")
    func publisherReplaysForwardsAndCancels() async {
        let model = SampleObservableBox()
        var received: [Int] = []

        let cancellable = ObservationToken.publisher { model.count }
            .sink { received.append($0) }

        // Initial current value is replayed synchronously on subscription.
        #expect(received == [0])

        model.count = 1
        #expect(await TestHelpers.waitUntil { received == [0, 1] })

        model.count = 2
        #expect(await TestHelpers.waitUntil { received == [0, 1, 2] })

        cancellable.cancel()
        await TestHelpers.waitForMainQueueTurn()
        model.count = 3
        await TestHelpers.waitForMainQueueTurn()
        #expect(received == [0, 1, 2])
    }

    @Test("publisher cancellation from a background thread does not violate main-actor isolation")
    func publisherCancelsSafelyOffMainThread() async {
        final class CancellableBox: @unchecked Sendable {
            var cancellable: AnyCancellable?
        }
        let model = SampleObservableBox()
        var received: [Int] = []
        let box = CancellableBox()
        box.cancellable = ObservationToken.publisher { model.count }
            .sink { received.append($0) }
        #expect(received == [0])

        await Task.detached {
            box.cancellable?.cancel()
            box.cancellable = nil
        }.value

        await TestHelpers.waitForMainQueueTurn()
        model.count = 1
        await TestHelpers.waitForMainQueueTurn()
        #expect(received == [0])
    }

    @Test("emitInitial delivers initial value once, avoids duplicates on immediate mutation, and respects cancel")
    func emitInitialDeliversOnceDeduplicatesAndRespectsCancel() async {
        let model = SampleObservableBox()
        var received: [String] = []

        let token = ObservationToken.observe({ model.label }, emitInitial: true) { value in
            received.append(value)
        }
        // Mutating synchronously before the initial async turn must deliver
        // both values in order without duplicating the mutated value.
        model.label = "updated"
        #expect(await TestHelpers.waitUntil { received == ["initial", "updated"] })
        await TestHelpers.waitForMainQueueTurn()
        #expect(received == ["initial", "updated"])
        token.cancel()

        // Cancelling before the next main-actor turn suppresses the initial callback.
        var cancelledValues: [String] = []
        let cancelled = ObservationToken.observe({ model.label }, emitInitial: true) { value in
            cancelledValues.append(value)
        }
        cancelled.cancel()
        await TestHelpers.waitForMainQueueTurn()
        #expect(cancelledValues.isEmpty)
    }
}
