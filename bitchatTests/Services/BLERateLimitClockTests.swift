import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("rate limits after a backward clock step")
struct BLERateLimitClockTests {
    @Test func logLimiterAllowsTheNextLineWhenTheClockStepsBack() {
        let limiter = BLELogRateLimiter(defaultMinimumInterval: 60)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(limiter.shouldLog(key: "ping", now: start))
        #expect(!limiter.shouldLog(key: "ping", now: start.addingTimeInterval(10)))
        #expect(limiter.shouldLog(key: "ping", now: start.addingTimeInterval(-5)))
    }

    @Test func peerDebouncerEmitsAgainWhenTheClockStepsBack() {
        var debouncer = BLEPeerEventDebouncer()
        let peer = PeerID(str: "1111111111111111")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(debouncer.shouldEmit(peerID: peer, now: start, minimumInterval: 30))
        #expect(!debouncer.shouldEmit(peerID: peer, now: start.addingTimeInterval(5), minimumInterval: 30))
        #expect(debouncer.shouldEmit(peerID: peer, now: start.addingTimeInterval(-1), minimumInterval: 30))
    }
}
