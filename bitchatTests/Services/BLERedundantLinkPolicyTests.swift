import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLERedundantLinkPolicyTests {
    private let peer = PeerID(str: "1122334455667788")
    private let otherPeer = PeerID(str: "8877665544332211")

    private func link(_ uuid: String, _ peerID: PeerID?, connected: Bool = true, writable: Bool = true, connectedAt: Date? = nil, authenticated: Bool = false) -> BLERedundantLinkPolicy.PeripheralLink {
        BLERedundantLinkPolicy.PeripheralLink(uuid: uuid, peerID: peerID, isConnected: connected, hasCharacteristic: writable, lastConnectedAt: connectedAt, isAuthenticated: authenticated)
    }

    @Test
    func singleBoundLinkNeedsNoConsolidation() {
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p1",
            mostRecentlyBoundUUID: "p1",
            links: [link("p1", peer), link("p2", otherPeer)],
            peerID: peer
        )
        #expect(kept == nil)
    }

    @Test
    func ingressLinkOfVerifiedAnnounceWinsOverReverseMap() {
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-ingress",
            mostRecentlyBoundUUID: "p-reverse",
            links: [link("p-ingress", peer), link("p-reverse", peer), link("p-stale", peer)],
            peerID: peer
        )
        #expect(kept == "p-ingress")
    }

    @Test
    func centralIngressFallsBackToMostRecentlyBoundLink() {
        // The announce arrived on the central link (a write), so no ingress
        // peripheral exists; the peer's reverse-mapped link survives.
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: nil,
            mostRecentlyBoundUUID: "p-reverse",
            links: [link("p-reverse", peer), link("p-stale", peer)],
            peerID: peer
        )
        #expect(kept == "p-reverse")
    }

    @Test
    func noLiveCandidateAmongBoundLinksRetiresNothing() {
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: nil,
            mostRecentlyBoundUUID: "p-disconnected",
            links: [link("p-disconnected", peer, connected: false), link("p1", peer), link("p2", peer)],
            peerID: peer
        )
        #expect(kept == nil)
    }

    @Test
    func characteristicLessAnchorLosesToWritableDuplicate() {
        // The ingress link is mid-service-rediscovery (no characteristic):
        // keeping it and cancelling the writable duplicate would strand
        // outbound traffic on the central link, so the writable
        // reverse-mapped link wins.
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-charless",
            mostRecentlyBoundUUID: "p-writable",
            links: [link("p-charless", peer, writable: false), link("p-writable", peer)],
            peerID: peer
        )
        #expect(kept == "p-writable")
    }

    @Test
    func writableDuplicateThatIsNoAnchorDefersConsolidation() {
        // Both anchors are characteristic-less but a writable third link
        // exists: never keep a charless link over it — wait for a later
        // announce instead of guessing which link to keep.
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-charless-1",
            mostRecentlyBoundUUID: "p-charless-2",
            links: [
                link("p-charless-1", peer, writable: false),
                link("p-charless-2", peer, writable: false),
                link("p-writable", peer)
            ],
            peerID: peer
        )
        #expect(kept == nil)
    }

    @Test
    func allCharacteristicLessDuplicatesStillConsolidateOnIngress() {
        // No writable link exists at all (all mid-rediscovery): the ingress
        // anchor still consolidates — no writable duplicate is at risk.
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-ingress",
            mostRecentlyBoundUUID: "p-stale",
            links: [link("p-ingress", peer, writable: false), link("p-stale", peer, writable: false)],
            peerID: peer
        )
        #expect(kept == "p-ingress")
    }

    @Test
    func retirementSparesKeptLinkUnboundLinksAndOtherPeers() {
        let retiring = BLERedundantLinkPolicy.peripheralUUIDsToRetire(
            links: [
                link("p-kept", peer),
                link("p-dup-1", peer),
                link("p-dup-2", peer),
                link("p-gone", peer, connected: false),
                link("p-unbound", nil),
                link("p-other", otherPeer)
            ],
            peerID: peer,
            keeping: "p-kept"
        )
        #expect(Set(retiring) == Set(["p-dup-1", "p-dup-2"]))
    }

    @Test
    func rotationCleanupWithNoSurvivorRetiresEveryBoundLink() {
        // Rotated-away identity: the rebound link now belongs to the new ID,
        // so every link still bound to the old ID is a stale duplicate.
        let retiring = BLERedundantLinkPolicy.peripheralUUIDsToRetire(
            links: [link("p-stale-1", peer), link("p-stale-2", peer)],
            peerID: peer,
            keeping: ""
        )
        #expect(Set(retiring) == Set(["p-stale-1", "p-stale-2"]))
    }

    // MARK: Connect-recency preference (the July 31 retire↔reconnect fix)

    @Test
    func newestConnectionWinsOverIngressAndBindingAnchors() {
        // Field oscillation: the restored old-address link (no connect
        // timestamp) carried the announce ingress AND the binding, so it
        // kept winning — and the cancelled fresh-address link kept getting
        // rediscovered and reconnected. Physical connect recency must beat
        // both announce anchors.
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-restored",
            mostRecentlyBoundUUID: "p-restored",
            links: [
                link("p-restored", peer),
                link("p-fresh", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == "p-fresh")
    }

    @Test
    func amongTimestampedLinksTheNewestWins() {
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-older",
            mostRecentlyBoundUUID: "p-older",
            links: [
                link("p-older", peer, connectedAt: now.addingTimeInterval(-30)),
                link("p-newer", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == "p-newer")
    }

    @Test
    func newestLinkMidDiscoveryDefersInsteadOfKeepingOlderWritable() {
        // The fresh connection hasn't finished service discovery, so it is
        // not writable yet. Keeping the older writable (restored) link now
        // would cancel the one connection on the currently advertised
        // address and recreate the oscillation — defer to a later announce.
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-writable",
            mostRecentlyBoundUUID: "p-writable",
            links: [
                link("p-writable", peer, connectedAt: now.addingTimeInterval(-30)),
                link("p-fresh-bare", peer, writable: false, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == nil)
    }

    @Test
    func restoredWritableAnchorAlsoDefersToFreshUnwritableLink() {
        // Same discovery window as above, but the writable duplicate is a
        // restored link with no connect timestamp at all — the exact field
        // topology. It must not win just because the fresh link is bare.
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-restored",
            mostRecentlyBoundUUID: "p-restored",
            links: [
                link("p-restored", peer),
                link("p-fresh-bare", peer, writable: false, connectedAt: Date())
            ],
            peerID: peer
        )
        #expect(kept == nil)
    }

    @Test
    func coNewestWritableLinkStillWinsOverBareTwin() {
        // Two links share the newest timestamp and one is writable: no
        // discovery window to wait out — the writable co-newest survives.
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: nil,
            mostRecentlyBoundUUID: nil,
            links: [
                link("p-bare", peer, writable: false, connectedAt: now),
                link("p-writable", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == "p-writable")
    }

    @Test
    func allUnwritableDuplicatesConsolidateByConnectRecency() {
        // No writable link exists at all: nothing can be stranded, so the
        // newest connection consolidates immediately.
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-older",
            mostRecentlyBoundUUID: "p-older",
            links: [
                link("p-older", peer, writable: false, connectedAt: now.addingTimeInterval(-30)),
                link("p-newer", peer, writable: false, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == "p-newer")
    }

    @Test
    func allRestoredLinksFallBackToAnnounceAnchors() {
        // No connect timestamps at all (every link restored): the legacy
        // ingress-then-binding preference still decides.
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-ingress",
            mostRecentlyBoundUUID: "p-bound",
            links: [link("p-ingress", peer), link("p-bound", peer)],
            peerID: peer
        )
        #expect(kept == "p-ingress")
    }

    @Test
    func timestampTiesBreakByAnchorsThenDeterministically() {
        let now = Date()
        let anchored = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-b",
            mostRecentlyBoundUUID: nil,
            links: [link("p-a", peer, connectedAt: now), link("p-b", peer, connectedAt: now)],
            peerID: peer
        )
        #expect(anchored == "p-b")

        let unanchored = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: nil,
            mostRecentlyBoundUUID: nil,
            links: [link("p-b", peer, connectedAt: now), link("p-a", peer, connectedAt: now)],
            peerID: peer
        )
        #expect(unanchored == "p-a")
    }

    // MARK: Noise-authenticated link preference

    @Test
    func olderOrRestoredAuthenticatedLinkWinsOverNewerUnauthenticatedDuplicate() {
        let now = Date()
        let timestamped = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-unauth",
            mostRecentlyBoundUUID: "p-unauth",
            links: [
                link("p-auth", peer, connectedAt: now.addingTimeInterval(-30), authenticated: true),
                link("p-unauth", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(timestamped == "p-auth")

        let restored = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-fresh-unauth",
            mostRecentlyBoundUUID: "p-fresh-unauth",
            links: [
                link("p-restored-auth", peer, authenticated: true),
                link("p-fresh-unauth", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(restored == "p-restored-auth")
    }

    @Test
    func unwritableAuthenticatedLinkDefersOnlyWhenWritableDuplicateExists() {
        let now = Date()
        let deferred = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-unauth-writable",
            mostRecentlyBoundUUID: "p-unauth-writable",
            links: [
                link("p-auth-bare", peer, writable: false, connectedAt: now.addingTimeInterval(-30), authenticated: true),
                link("p-unauth-writable", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(deferred == nil)

        let allBare = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-unauth-bare",
            mostRecentlyBoundUUID: "p-unauth-bare",
            links: [
                link("p-auth-bare", peer, writable: false, connectedAt: now.addingTimeInterval(-30), authenticated: true),
                link("p-unauth-bare", peer, writable: false, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(allBare == "p-auth-bare")
    }

    @Test
    func multipleAuthenticatedLinksPreferNewestAndIgnoreUnauthenticated() {
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-unauth-newest",
            mostRecentlyBoundUUID: "p-unauth-newest",
            links: [
                link("p-auth-older", peer, connectedAt: now.addingTimeInterval(-30), authenticated: true),
                link("p-auth-newer", peer, connectedAt: now.addingTimeInterval(-10), authenticated: true),
                link("p-unauth-newest", peer, writable: false, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == "p-auth-newer")
    }

    @Test
    func newerAuthenticatedLinkMidDiscoveryDefersWithoutDroppingToOlderAuthenticated() {
        let now = Date()
        let kept = BLERedundantLinkPolicy.keptPeripheralUUID(
            ingressPeripheralUUID: "p-unauth-writable",
            mostRecentlyBoundUUID: "p-unauth-writable",
            links: [
                link("p-auth-older", peer, connectedAt: now.addingTimeInterval(-30), authenticated: true),
                link("p-auth-newer-bare", peer, writable: false, connectedAt: now.addingTimeInterval(-10), authenticated: true),
                link("p-unauth-writable", peer, connectedAt: now)
            ],
            peerID: peer
        )
        #expect(kept == nil)
    }
}
