//
// ObservationTokenTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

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

        // Writing the same value still triggers @Observable willSet,
        // but the Equatable overload suppresses duplicate delivery.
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
}
