//
// ChatPeerListCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatPeerListCoordinator` against a mock `ChatPeerListContext` —
// proving the coordinator works without a `ChatViewModel`, following the
// `ChatDeliveryCoordinatorContextTests` /
// `ChatTransportEventCoordinatorContextTests` exemplars.
//
// Scope note: the network-availability notification now posts through the
// injected `ChatPeerListContext` (`notifyNetworkAvailable(peerCount:)`), so
// its gating is covered here; the wall-clock timer-driven reset flows are
// covered by integration-level tests.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatPeerListContext` proving that
/// `ChatPeerListCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatPeerListContext: ChatPeerListContext {
    // Connection & chat state
    var privateChats: [PeerID: [BitchatMessage]] = [:]

    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        privateChats[peerID] ?? []
    }
    var unreadPrivateMessages: Set<PeerID> = []
    var hasTrackedPrivateChatSelection = false
    private(set) var updatePrivateChatPeerIfNeededCount = 0
    private(set) var cleanupOldReadReceiptsCount = 0

    func markPrivateChatRead(_ peerID: PeerID) {
        unreadPrivateMessages.remove(peerID)
    }

    func updatePrivateChatPeerIfNeeded() {
        updatePrivateChatPeerIfNeededCount += 1
    }

    func cleanupOldReadReceipts() {
        cleanupOldReadReceiptsCount += 1
    }

    // Peers & sessions
    var unifiedPeers: [BitchatPeer] = []
    var unifiedFavorites: [BitchatPeer] = []
    var connectedMeshPeers: Set<PeerID> = []
    var reachableMeshPeers: Set<PeerID> = []
    var activeMeshPeerCountValue = 0
    private(set) var updateEncryptionStatusForPeersCount = 0

    func isPeerConnected(_ peerID: PeerID) -> Bool { connectedMeshPeers.contains(peerID) }
    func isPeerReachable(_ peerID: PeerID) -> Bool { reachableMeshPeers.contains(peerID) }
    func activeMeshPeerCount() -> Int { activeMeshPeerCountValue }
    func updateEncryptionStatusForPeers() { updateEncryptionStatusForPeersCount += 1 }

    // Notifications
    private(set) var networkAvailableNotifications: [Int] = []
    var meshLastDisconnectedAt: Date?
    var meshLastCompletedEmptyInterval: MeshEmptyInterval?

    func notifyNetworkAvailable(peerCount: Int) {
        networkAvailableNotifications.append(peerCount)
    }

}

// MARK: - Helpers

/// Lets the coordinator's internal `Task { @MainActor … }` hops run.
@MainActor
private func drainMainActorTasks() async {
    for _ in 0..<10 { await Task.yield() }
}

private func makeMessage(id: String, senderPeerID: PeerID? = nil) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: "alice",
        content: "hello",
        timestamp: Date(),
        isRelay: false,
        isPrivate: true,
        recipientNickname: "me",
        senderPeerID: senderPeerID
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatPeerListCoordinator` against `MockChatPeerListContext` with
/// no `ChatViewModel`.
struct ChatPeerListCoordinatorContextTests {

    @Test @MainActor
    func synchronousPeerListUpdate_appliesBeforeReturning() {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)
        let peerID = PeerID(str: "0011223344556677")

        coordinator.didUpdatePeerListSynchronously([peerID])

        #expect(context.updateEncryptionStatusForPeersCount == 1)
        #expect(context.cleanupOldReadReceiptsCount == 1)
    }

    @Test @MainActor
    func didUpdatePeerList_updatesConnectionSessionsAndEncryptionStatus() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")

        // Empty list: read-receipt hygiene and encryption status still run.
        coordinator.didUpdatePeerList([])
        await drainMainActorTasks()
        #expect(context.cleanupOldReadReceiptsCount == 1)
        #expect(context.updateEncryptionStatusForPeersCount == 1)

        // Non-empty list: encryption status & read receipts updated.
        coordinator.didUpdatePeerList([peerA, peerB])
        await drainMainActorTasks()
        #expect(context.updateEncryptionStatusForPeersCount == 2)
        #expect(context.cleanupOldReadReceiptsCount == 2)
    }

    @Test @MainActor
    func didUpdatePeerList_refreshesPrivateChatPeerOnlyWhenSelectionIsTracked() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)
        let peerID = PeerID(str: "0011223344556677")

        coordinator.didUpdatePeerList([peerID])
        await drainMainActorTasks()
        #expect(context.updatePrivateChatPeerIfNeededCount == 0)

        context.hasTrackedPrivateChatSelection = true
        coordinator.didUpdatePeerList([peerID])
        await drainMainActorTasks()
        #expect(context.updatePrivateChatPeerIfNeededCount == 1)
    }

    @Test @MainActor
    func didUpdatePeerList_removesStaleUnreadPeerIDsButKeepsBackedConversations() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)

        let currentPeer = PeerID(str: "0011223344556677")
        let staleShortPeer = PeerID(str: "8899aabbccddeeff")
        let geoDMWithMessages = PeerID(str: "nostr_" + String(repeating: "ab", count: 8))
        let geoDMWithoutMessages = PeerID(str: "nostr_" + String(repeating: "cd", count: 8))
        let noiseKeyWithMessages = PeerID(str: String(repeating: "ef", count: 32))

        context.unifiedPeers = [
            BitchatPeer(
                peerID: currentPeer,
                noisePublicKey: Data(repeating: 0x01, count: 32),
                nickname: "alice"
            )
        ]
        context.unreadPrivateMessages = [
            currentPeer,
            staleShortPeer,
            geoDMWithMessages,
            geoDMWithoutMessages,
            noiseKeyWithMessages
        ]
        context.privateChats = [
            geoDMWithMessages: [makeMessage(id: "geo-1")],
            noiseKeyWithMessages: [makeMessage(id: "noise-1")]
        ]

        coordinator.didUpdatePeerList([currentPeer])
        await drainMainActorTasks()

        // Stale IDs without a backing conversation are dropped; geo-DM and
        // Noise-key IDs with stored messages survive, as does the live peer.
        #expect(context.unreadPrivateMessages == [currentPeer, geoDMWithMessages, noiseKeyWithMessages])
        #expect(context.cleanupOldReadReceiptsCount == 1)
    }

    @Test @MainActor
    func didUpdatePeerList_preservesEmptyStableAliasesForConnectedPeersAndFavorites() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)

        let connectedKey = Data(repeating: 0x22, count: 32)
        let connectedShortPeer = PeerID(publicKey: connectedKey)
        let connectedStablePeer = PeerID(hexData: connectedKey)
        let disconnectedShortPeer = PeerID(publicKey: Data(repeating: 0x33, count: 32))

        let oneSidedFavKey = Data(repeating: 0x44, count: 32)
        let oneSidedFavStablePeer = PeerID(hexData: oneSidedFavKey)
        let oneSidedFavStaleShortPeer = PeerID(publicKey: oneSidedFavKey)

        let unauthenticatedPeer = PeerID(str: "1234567890abcdef")

        context.unifiedPeers = [
            BitchatPeer(
                peerID: connectedShortPeer,
                noisePublicKey: connectedKey,
                nickname: "alice",
                isConnected: true
            ),
            BitchatPeer(
                peerID: unauthenticatedPeer,
                noisePublicKey: Data([0xAA, 0xBB]),
                nickname: "passerby",
                isConnected: true
            )
        ]
        context.unifiedFavorites = [
            BitchatPeer(
                peerID: oneSidedFavStablePeer,
                noisePublicKey: oneSidedFavKey,
                nickname: "cara"
            )
        ]
        context.unreadPrivateMessages = [
            connectedShortPeer,
            connectedStablePeer,
            disconnectedShortPeer,
            oneSidedFavStablePeer,
            oneSidedFavStaleShortPeer
        ]

        coordinator.didUpdatePeerList([connectedShortPeer, unauthenticatedPeer])
        await drainMainActorTasks()

        #expect(context.unreadPrivateMessages == [
            connectedShortPeer,
            connectedStablePeer,
            oneSidedFavStablePeer
        ])
    }

    @Test @MainActor
    func didUpdatePeerList_notifiesNetworkAvailableOncePerCooldownForNewMeshPeers() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        context.connectedMeshPeers = [peerA, peerB]

        // First sighting of a mesh-active peer notifies with the mesh peer count.
        coordinator.didUpdatePeerList([peerA])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])

        // The same peer again is not new — no repeat notification.
        coordinator.didUpdatePeerList([peerA])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])

        // A genuinely new peer inside the cooldown window stays silent too.
        coordinator.didUpdatePeerList([peerA, peerB])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])
    }

    @Test @MainActor
    func didUpdatePeerList_peerJoiningExistingMeshDoesNotNotify() async {
        // Cooldown zero so this proves the empty-transition gate alone — a
        // new peer joining while already meshed must stay silent even with
        // the cooldown long expired (the sitting-idle re-notify bug).
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context, notificationCooldownSeconds: 0)
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        context.connectedMeshPeers = [peerA, peerB]

        coordinator.didUpdatePeerList([peerA])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])

        // peerB arrives while peerA is still connected: no notification.
        coordinator.didUpdatePeerList([peerA, peerB])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])

        // Repeat events while idle keep staying silent.
        coordinator.didUpdatePeerList([peerA, peerB])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])
    }

    @Test @MainActor
    func didUpdatePeerList_briefMeshFlapDoesNotRenotify() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context, notificationCooldownSeconds: 0)
        let peerA = PeerID(str: "0011223344556677")
        context.connectedMeshPeers = [peerA]

        coordinator.didUpdatePeerList([peerA])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])

        // Link flap: empty list, then the peer returns before the 30s empty
        // confirmation fires — silent.
        coordinator.didUpdatePeerList([])
        await drainMainActorTasks()
        coordinator.didUpdatePeerList([peerA])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications == [1])
    }

    @Test @MainActor
    func didUpdatePeerList_meshInactivePeersNeverNotify() async {
        let context = MockChatPeerListContext()
        let coordinator = ChatPeerListCoordinator(context: context)
        let peerA = PeerID(str: "0011223344556677")

        // Peer present but neither connected nor reachable: no notification.
        coordinator.didUpdatePeerList([peerA])
        await drainMainActorTasks()
        #expect(context.networkAvailableNotifications.isEmpty)
    }

    @Test @MainActor
    func didUpdatePeerList_suspendedAfterEmptyMeshResetsByWallClockAndRenotifies() {
        let context = MockChatPeerListContext()
        var currentDate = Date(timeIntervalSince1970: 1_000)
        let coordinator = ChatPeerListCoordinator(
            context: context,
            now: { currentDate }
        )
        let peerA = PeerID(str: "0011223344556677")
        context.connectedMeshPeers = [peerA]

        // Initial sighting notifies.
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        // Mesh goes empty at t+10s, then app is suspended before the 30s Timer fires.
        currentDate = currentDate.addingTimeInterval(10)
        context.connectedMeshPeers = []
        coordinator.didUpdatePeerListSynchronously([])

        // Peer returns after both the 30s empty confirmation and 300s cooldown elapsed.
        currentDate = currentDate.addingTimeInterval(TransportConfig.networkNotificationCooldownSeconds + 30)
        context.connectedMeshPeers = [peerA]
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1, 1])
    }

    @Test @MainActor
    func didUpdatePeerList_suspendedAfterDisconnectWithReachabilityOnlyResetsByWallClockAndRenotifies() {
        let context = MockChatPeerListContext()
        var currentDate = Date(timeIntervalSince1970: 2_000)
        let coordinator = ChatPeerListCoordinator(
            context: context,
            now: { currentDate }
        )
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        context.connectedMeshPeers = [peerA]

        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        // Peer A disconnects while backgrounded: no longer connected, still
        // reachability-retained so `[]` never arrives before iOS suspends the app.
        currentDate = currentDate.addingTimeInterval(20)
        context.connectedMeshPeers = []
        context.reachableMeshPeers = [peerA]
        coordinator.didUpdatePeerListSynchronously([peerA])

        // Brief reconnect (25s < 90s reachability + empty grace) stays silent.
        currentDate = currentDate.addingTimeInterval(25)
        context.connectedMeshPeers = [peerA]
        context.reachableMeshPeers = []
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        // Disconnect again into reachability-only state, then stay suspended
        // past reachability retention + empty confirmation + cooldown.
        currentDate = currentDate.addingTimeInterval(15)
        context.connectedMeshPeers = []
        context.reachableMeshPeers = [peerA]
        coordinator.didUpdatePeerListSynchronously([peerA])

        currentDate = currentDate.addingTimeInterval(TransportConfig.networkNotificationCooldownSeconds + 60)
        context.connectedMeshPeers = [peerB]
        context.reachableMeshPeers = []
        coordinator.didUpdatePeerListSynchronously([peerB])
        #expect(context.networkAvailableNotifications == [1, 1])
    }

    @Test @MainActor
    func didUpdatePeerList_suspendedEmptyShorterThanConfirmationStaysSilent() {
        let context = MockChatPeerListContext()
        var currentDate = Date(timeIntervalSince1970: 3_000)
        let coordinator = ChatPeerListCoordinator(
            context: context,
            notificationCooldownSeconds: 0,
            now: { currentDate }
        )
        let peerA = PeerID(str: "0011223344556677")
        context.connectedMeshPeers = [peerA]

        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        currentDate = currentDate.addingTimeInterval(10)
        context.connectedMeshPeers = []
        coordinator.didUpdatePeerListSynchronously([])

        // Returns after 25s (< 30s empty confirmation) — treated as a brief flap.
        currentDate = currentDate.addingTimeInterval(TransportConfig.uiMeshEmptyConfirmationSeconds - 5)
        context.connectedMeshPeers = [peerA]
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])
    }

    @Test @MainActor
    func didUpdatePeerList_continuousConnectionAcrossLongSilenceDoesNotRenotify() {
        let context = MockChatPeerListContext()
        var currentDate = Date(timeIntervalSince1970: 4_000)
        let coordinator = ChatPeerListCoordinator(
            context: context,
            notificationCooldownSeconds: 0,
            now: { currentDate }
        )
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        context.connectedMeshPeers = [peerA]

        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        // 20 minutes pass while peerA stays continuously connected, then peerB joins.
        currentDate = currentDate.addingTimeInterval(1_200)
        context.connectedMeshPeers = [peerA, peerB]
        coordinator.didUpdatePeerListSynchronously([peerA, peerB])
        #expect(context.networkAvailableNotifications == [1])
    }

    @Test @MainActor
    func didUpdatePeerList_reachableOnlyArrivalAfterWallClockResetDoesNotRetriggerImmediately() {
        let context = MockChatPeerListContext()
        var currentDate = Date(timeIntervalSince1970: 5_000)
        let coordinator = ChatPeerListCoordinator(
            context: context,
            notificationCooldownSeconds: 0,
            now: { currentDate }
        )
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        let peerC = PeerID(str: "1122334455667788")
        context.connectedMeshPeers = [peerA]

        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        currentDate = currentDate.addingTimeInterval(10)
        context.connectedMeshPeers = []
        context.reachableMeshPeers = [peerA]
        coordinator.didUpdatePeerListSynchronously([peerA])

        // Past the 90s disconnected grace, peerB arrives reachable-only and notifies once.
        currentDate = currentDate.addingTimeInterval(200)
        context.reachableMeshPeers = [peerB]
        coordinator.didUpdatePeerListSynchronously([peerB])
        #expect(context.networkAvailableNotifications == [1, 1])

        // 1s later peerC also appears reachable-only — must not re-reset using the old timestamp.
        currentDate = currentDate.addingTimeInterval(1)
        context.reachableMeshPeers = [peerB, peerC]
        coordinator.didUpdatePeerListSynchronously([peerB, peerC])
        #expect(context.networkAvailableNotifications == [1, 1])
    }

    @Test @MainActor
    func didUpdatePeerList_suspendedBeforeMainActorDisconnectUsesTransportEmptyIntervalToRenotify() {
        let context = MockChatPeerListContext()
        var currentDate = Date(timeIntervalSince1970: 6_000)
        let coordinator = ChatPeerListCoordinator(
            context: context,
            now: { currentDate }
        )
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        context.connectedMeshPeers = [peerA]

        // Initial sighting notifies once.
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        // Simulate iOS suspending right after the transport disconnected at t+10s
        // BEFORE any empty `didUpdatePeerList` Task ran on MainActor.
        let disconnectedAt = currentDate.addingTimeInterval(10)

        // Brief 5s flap recorded by transport stays silent even if later updates occur.
        let briefReconnect = disconnectedAt.addingTimeInterval(5)
        currentDate = briefReconnect
        context.meshLastCompletedEmptyInterval = MeshEmptyInterval(
            disconnectedAt: disconnectedAt,
            reconnectedAt: briefReconnect
        )
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1])

        // Hours later, after a real disconnect where MainActor never saw `[]`,
        // the transport records the long completed empty interval on reconnect.
        let longDisconnectedAt = currentDate.addingTimeInterval(20)
        let longReconnectedAt = longDisconnectedAt.addingTimeInterval(3_600)
        currentDate = longReconnectedAt
        context.meshLastCompletedEmptyInterval = MeshEmptyInterval(
            disconnectedAt: longDisconnectedAt,
            reconnectedAt: longReconnectedAt
        )
        coordinator.didUpdatePeerListSynchronously([peerA])
        #expect(context.networkAvailableNotifications == [1, 1])

        // A second peer joining immediately after must not re-consume the same
        // empty interval and double-notify.
        currentDate = currentDate.addingTimeInterval(2)
        context.connectedMeshPeers = [peerA, peerB]
        coordinator.didUpdatePeerListSynchronously([peerA, peerB])
        #expect(context.networkAvailableNotifications == [1, 1])
    }
}
