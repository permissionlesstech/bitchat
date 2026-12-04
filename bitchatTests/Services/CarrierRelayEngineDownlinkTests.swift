import Foundation
import Testing
@testable import bitchat

@MainActor
struct CarrierRelayEngineDownlinkTests {
    private func event(_ id: String) throws -> NostrEvent {
        let json = try JSONSerialization.data(withJSONObject: [
            "id": id,
            "pubkey": String(repeating: "a", count: 64),
            "created_at": 1_700_000_000,
            "kind": 1,
            "tags": [] as [[String]],
            "content": "hi",
            "sig": String(repeating: "b", count: 128)
        ])
        return try JSONDecoder().decode(NostrEvent.self, from: json)
    }

    private func engine(maxPending: Int) -> CarrierRelayEngine {
        CarrierRelayEngine(
            config: .init(
                maxQueuedUplinks: 4,
                maxQueuedUplinksPerDepositor: 2,
                uplinkEventsPerMinutePerDepositor: 4,
                downlinkEventsPerMinute: 10,
                maxPendingDownlinks: maxPending,
                maxEventAgeSeconds: 120,
                maxTrackedEventIDs: 32
            ),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @Test func enqueueDropsTheOldestPastTheCap() throws {
        let relay = engine(maxPending: 2)
        relay.enqueuePendingDownlink(event: try event(String(repeating: "1", count: 64)), scope: "u4pruy")
        relay.enqueuePendingDownlink(event: try event(String(repeating: "2", count: 64)), scope: "u4pruy")
        relay.enqueuePendingDownlink(event: try event(String(repeating: "3", count: 64)), scope: "u4pruy")
        #expect(!relay.hasPendingDownlink(String(repeating: "1", count: 64)))
        #expect(relay.hasPendingDownlink(String(repeating: "2", count: 64)))
        #expect(relay.hasPendingDownlink(String(repeating: "3", count: 64)))
    }

    @Test func removePendingDownlinkDropsOnlyTheMatchingEvent() throws {
        let relay = engine(maxPending: 4)
        let keep = String(repeating: "2", count: 64)
        let drop = String(repeating: "3", count: 64)
        relay.enqueuePendingDownlink(event: try event(keep), scope: "mesh")
        relay.enqueuePendingDownlink(event: try event(drop), scope: "mesh")
        relay.removePendingDownlinks { $0.event.id == drop }
        #expect(relay.hasPendingDownlink(keep))
        #expect(!relay.hasPendingDownlink(drop))
    }
}
