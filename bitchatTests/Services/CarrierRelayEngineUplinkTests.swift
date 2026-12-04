import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct CarrierRelayEngineUplinkTests {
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

    private func engine() -> CarrierRelayEngine {
        CarrierRelayEngine(
            config: .init(
                maxQueuedUplinks: 2,
                maxQueuedUplinksPerDepositor: 10,
                uplinkEventsPerMinutePerDepositor: 10,
                downlinkEventsPerMinute: 10,
                maxPendingDownlinks: 4,
                maxEventAgeSeconds: 120,
                maxTrackedEventIDs: 32
            ),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @Test func enqueueKeepsTheNewestUplinks() throws {
        let relay = engine()
        let a = PeerID(str: "aaaaaaaaaaaaaaaa")
        #expect(relay.enqueueUplink(depositor: a, scope: "mesh", event: try event(String(repeating: "1", count: 64))))
        #expect(relay.enqueueUplink(depositor: a, scope: "mesh", event: try event(String(repeating: "2", count: 64))))
        #expect(relay.enqueueUplink(depositor: a, scope: "mesh", event: try event(String(repeating: "3", count: 64))))
        #expect(relay.queuedUplinks.count == 2)
        #expect(!relay.queuedUplinks.contains { $0.event.id == String(repeating: "1", count: 64) })
        #expect(relay.queuedUplinks.contains { $0.event.id == String(repeating: "3", count: 64) })
    }

    @Test func flushPublishesOnlyTheLiveUplinks() throws {
        let relay = engine()
        let a = PeerID(str: "aaaaaaaaaaaaaaaa")
        _ = relay.enqueueUplink(depositor: a, scope: "mesh", event: try event(String(repeating: "1", count: 64)))
        _ = relay.enqueueUplink(depositor: a, scope: "mesh", event: try event(String(repeating: "2", count: 64)))
        _ = relay.enqueueUplink(depositor: a, scope: "mesh", event: try event(String(repeating: "3", count: 64)))
        var sent: [String] = []
        relay.flushQueuedUplinks { event, _ in sent.append(event.id) }
        #expect(sent == [String(repeating: "2", count: 64), String(repeating: "3", count: 64)])
        #expect(relay.queuedUplinks.isEmpty)
    }
}
