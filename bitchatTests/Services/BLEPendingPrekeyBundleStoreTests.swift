import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("pending prekey bundle store")
struct BLEPendingPrekeyBundleStoreTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func owner(_ index: Int) -> PeerID {
        PeerID(str: String(format: "%016x", index))
    }

    private func packet(_ marker: UInt8) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: Data([marker]),
            recipientID: nil,
            timestamp: 0,
            payload: Data([marker]),
            signature: nil,
            ttl: 1
        )
    }

    @Test func latestBundleForAnOwnerReplacesTheEarlierOne() {
        var store = BLEPendingPrekeyBundleStore()
        store.stash(packet(1), for: owner(1), now: t0)
        store.stash(packet(2), for: owner(1), now: t0)
        #expect(store.peek(for: owner(1), now: t0)?.payload == Data([2]))
        #expect(store.count == 1)
    }

    @Test func expiredBundleIsNotReturned() {
        var store = BLEPendingPrekeyBundleStore(config: .init(capacity: 4, ttlSeconds: 10))
        store.stash(packet(1), for: owner(1), now: t0)
        #expect(store.peek(for: owner(1), now: t0.addingTimeInterval(11)) == nil)
        #expect(store.count == 0)
    }

    @Test func burstOfUnattributableBundlesDoesNotWedgeTheStash() {
        var store = BLEPendingPrekeyBundleStore(config: .init(capacity: 2, ttlSeconds: 600))
        store.stash(packet(1), for: owner(1), now: t0)
        store.stash(packet(2), for: owner(2), now: t0)
        store.stash(packet(3), for: owner(3), now: t0)
        #expect(store.count == 2)
        #expect(store.peek(for: owner(1), now: t0) == nil)
        #expect(store.peek(for: owner(3), now: t0)?.payload == Data([3]))
    }

    @Test func expiredEntriesAreSweptSoTheyDoNotCostCapacity() {
        var store = BLEPendingPrekeyBundleStore(config: .init(capacity: 1, ttlSeconds: 10))
        store.stash(packet(1), for: owner(1), now: t0)
        store.stash(packet(2), for: owner(2), now: t0.addingTimeInterval(11))
        #expect(store.peek(for: owner(1), now: t0.addingTimeInterval(11)) == nil)
        #expect(store.peek(for: owner(2), now: t0.addingTimeInterval(11))?.payload == Data([2]))
    }

    @Test func defaultTTLRetainsBundleThroughoutDedupWindow() {
        #expect(TransportConfig.prekeyBundlePendingTTLSeconds > TransportConfig.messageDedupMaxAgeSeconds)
        var store = BLEPendingPrekeyBundleStore()
        store.stash(packet(1), for: owner(1), now: t0)
        #expect(store.peek(for: owner(1), now: t0.addingTimeInterval(
            TransportConfig.messageDedupMaxAgeSeconds
        ))?.payload == Data([1]))
    }
}
