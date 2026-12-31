//
// RejectionTallyTests.swift
// PushGatewayTests
//

import Foundation
import Testing
@testable import PushGatewayCore

// Each test compares the full line. So a line with a client IP, a pubkey or a
// device token also fails these tests.
struct RejectionTallyTests {
    private let start = Date(timeIntervalSince1970: 1_750_000_000)

    @Test func firstRejectionGivesALineAtOnce() {
        let tally = RejectionTally()
        #expect(tally.record(status: 429, now: start) == "rejected: 401=0 429=1 503=0")
    }

    @Test func rejectionInsideTheIntervalGivesNoLine() {
        let tally = RejectionTally()
        _ = tally.record(status: 429, now: start)
        #expect(tally.record(status: 401, now: start.addingTimeInterval(1)) == nil)
        #expect(tally.record(status: 503, now: start.addingTimeInterval(59.9)) == nil)
    }

    @Test func lineAfterTheIntervalHoldsTheCountsSinceTheLastLine() {
        let tally = RejectionTally()
        _ = tally.record(status: 429, now: start)
        #expect(tally.record(status: 401, now: start.addingTimeInterval(1)) == nil)
        #expect(tally.record(status: 429, now: start.addingTimeInterval(60)) == "rejected: 401=1 429=1 503=0")
    }

    @Test func countsResetAfterALine() {
        let tally = RejectionTally()
        #expect(tally.record(status: 429, now: start) == "rejected: 401=0 429=1 503=0")
        #expect(tally.record(status: 503, now: start.addingTimeInterval(60)) == "rejected: 401=0 429=0 503=1")
    }

    @Test func otherStatusesAreNotCountedAndGiveNoLine() {
        let tally = RejectionTally()
        for status in [200, 400, 404, 413, 502] {
            #expect(tally.record(status: status, now: start) == nil)
        }
        // The statuses above did not start an interval. So this line comes at once.
        #expect(tally.record(status: 503, now: start.addingTimeInterval(1)) == "rejected: 401=0 429=0 503=1")

        // After the interval, only a counted status gives the next line.
        #expect(tally.record(status: 401, now: start.addingTimeInterval(2)) == nil)
        #expect(tally.record(status: 200, now: start.addingTimeInterval(120)) == nil)
        #expect(tally.record(status: 429, now: start.addingTimeInterval(120)) == "rejected: 401=1 429=1 503=0")
    }
}
