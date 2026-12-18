import Foundation
import Testing
@testable import bitchat

struct BLEPendingConnectEvictionPolicyTests {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func link(
        _ uuid: String,
        connecting: Bool = true,
        connected: Bool = false,
        background: Bool = true,
        armedAt: Date? = nil
    ) -> BLEPendingConnectEvictionPolicy.PeripheralLink {
        BLEPendingConnectEvictionPolicy.PeripheralLink(
            uuid: uuid,
            isConnecting: connecting,
            isConnected: connected,
            isBackgroundPendingConnect: background,
            pendingArmedAt: armedAt
        )
    }

    @Test
    func liveConnectAttemptIsNeverEvicted() {
        // "a-live" would win every tie-break if it qualified.
        let live = link("a-live", background: false)

        #expect(BLEPendingConnectEvictionPolicy.oldestEvictableUUID(links: [live]) == nil)
        #expect(BLEPendingConnectEvictionPolicy.oldestEvictableUUID(
            links: [live, link("b-background", armedAt: base)]
        ) == "b-background")
    }

    @Test
    func connectedAndIdleLinksAreNeverEvicted() {
        let victim = BLEPendingConnectEvictionPolicy.oldestEvictableUUID(links: [
            link("connected", connecting: false, connected: true),
            link("idle", connecting: false)
        ])
        #expect(victim == nil)
    }

    @Test
    func excludedPeripheralIsSkipped() {
        let links = [link("a", armedAt: base), link("b", armedAt: base.addingTimeInterval(1))]

        #expect(BLEPendingConnectEvictionPolicy.oldestEvictableUUID(links: links, excluding: "a") == "b")
        #expect(BLEPendingConnectEvictionPolicy.oldestEvictableUUID(links: [links[0]], excluding: "a") == nil)
    }

    @Test
    func restoredThenOldestArmedThenUUIDOrderDecides() {
        let restored = link("z-restored")
        let older = link("y-older", armedAt: base)
        let olderTwin = link("x-older", armedAt: base)
        let newer = link("a-newer", armedAt: base.addingTimeInterval(60))

        #expect(BLEPendingConnectEvictionPolicy.oldestEvictableUUID(
            links: [newer, older, olderTwin, restored]
        ) == "z-restored")
        #expect(BLEPendingConnectEvictionPolicy.oldestEvictableUUID(
            links: [newer, older, olderTwin]
        ) == "x-older")
    }
}
