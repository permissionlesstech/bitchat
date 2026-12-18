import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatPeerListCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap (see `ChatPeerListCoordinatorContextTests`).
@MainActor
protocol ChatPeerListContext: AnyObject {
    // MARK: Connection & chat state
    /// A single private chat's timeline (store-direct lookup on
    /// `ChatViewModel`; no `privateChats` dictionary build).
    func privateMessages(for peerID: PeerID) -> [BitchatMessage]
    var unreadPrivateMessages: Set<PeerID> { get }
    /// Clears the peer's unread flag (single-writer store intent).
    func markPrivateChatRead(_ peerID: PeerID)
    var hasTrackedPrivateChatSelection: Bool { get }
    func updatePrivateChatPeerIfNeeded()
    func cleanupOldReadReceipts()

    // MARK: Peers & sessions
    var unifiedPeers: [BitchatPeer] { get }
    var unifiedFavorites: [BitchatPeer] { get }
    func isPeerConnected(_ peerID: PeerID) -> Bool
    func isPeerReachable(_ peerID: PeerID) -> Bool
    /// Number of mesh peers currently connected or reachable, from the
    /// transport's live peer snapshots.
    func activeMeshPeerCount() -> Int
    func updateEncryptionStatusForPeers()

    // MARK: Notifications
    /// Posts the "bitchatters nearby" local notification.
    func notifyNetworkAvailable(peerCount: Int)

    /// Ground-truth transport timestamp when connected peers dropped to 0
    /// (nil while connected or before any peer connected).
    var meshLastDisconnectedAt: Date? { get }

    /// Most recent completed empty-mesh interval (`>0 -> 0 -> >0`) recorded by
    /// the transport, surviving MainActor suspension between disconnect and reconnect.
    var meshLastCompletedEmptyInterval: MeshEmptyInterval? { get }
}

extension ChatPeerListContext {
    var meshLastDisconnectedAt: Date? { nil }
    var meshLastCompletedEmptyInterval: MeshEmptyInterval? { nil }
}

extension ChatViewModel: ChatPeerListContext {
    // `isConnected`, `privateMessages(for:)`, `unreadPrivateMessages`,
    // `hasTrackedPrivateChatSelection`, `updatePrivateChatPeerIfNeeded()`,
    // `cleanupOldReadReceipts()`, `unifiedPeers`, `unifiedFavorites`,
    // `isPeerConnected(_:)`, `isPeerReachable(_:)`,
    // `registerEphemeralSession(peerID:)`, and `updateEncryptionStatusForPeers()`
    // are shared requirements with the other contexts or satisfied by existing
    // `ChatViewModel` members. The member below flattens the nested transport
    // access into an intent-named call.

    func activeMeshPeerCount() -> Int {
        meshService
            .currentPeerSnapshots()
            .filter { snapshot in
                snapshot.isConnected || meshService.isPeerReachable(snapshot.peerID)
            }
            .count
    }

    func notifyNetworkAvailable(peerCount: Int) {
        NotificationService.shared.sendNetworkAvailableNotification(peerCount: peerCount)
    }

    var meshLastDisconnectedAt: Date? {
        (meshService as? MeshBackgroundLifecycleControlling)?.lastAllPeersDisconnectedAt
    }

    var meshLastCompletedEmptyInterval: MeshEmptyInterval? {
        (meshService as? MeshBackgroundLifecycleControlling)?.lastCompletedEmptyInterval
    }
}

@MainActor
final class ChatPeerListCoordinator {
    private weak var context: (any ChatPeerListContext)?
    private var recentlySeenPeers: Set<PeerID> = []
    // The "bitchatters nearby" notification only fires on the transition from
    // an empty mesh to a populated one — joining peers while already meshed
    // are visible in the app and must not notify. Set back to true only after
    // a confirmed-empty reset, so brief link flaps stay silent.
    private var meshWasEmpty = true
    private var lastNetworkNotificationTime = Date.distantPast
    // Wall-clock timestamps for suspended-app recovery: iOS suspends RunLoop
    // timers and BLE maintenance while backgrounded, so an empty mesh or a
    // disconnect into reachability-only state can be overtaken by suspension
    // before the 30s empty-confirmation timer fires.
    private var meshEmptySince: Date?
    private var noConnectedPeersSince: Date?
    private var lastConsumedEmptyIntervalReconnectedAt: Date?
    nonisolated(unsafe) private var networkResetTimer: Timer?
    nonisolated(unsafe) private var networkEmptyTimer: Timer?
    private let networkResetGraceSeconds = TransportConfig.networkResetGraceSeconds
    private let emptyConfirmationSeconds = TransportConfig.uiMeshEmptyConfirmationSeconds
    private let disconnectedReachabilityGraceSeconds =
        TransportConfig.bleReachabilityRetentionVerifiedSeconds + TransportConfig.uiMeshEmptyConfirmationSeconds
    private let notificationCooldownSeconds: TimeInterval
    private let now: () -> Date

    init(
        context: any ChatPeerListContext,
        notificationCooldownSeconds: TimeInterval = TransportConfig.networkNotificationCooldownSeconds,
        now: @escaping () -> Date = Date.init
    ) {
        self.context = context
        self.notificationCooldownSeconds = notificationCooldownSeconds
        self.now = now
    }

    deinit {
        networkResetTimer?.invalidate()
        networkEmptyTimer?.invalidate()
    }

    nonisolated func didUpdatePeerList(_ peers: [PeerID]) {
        Task { @MainActor [weak self] in
            self?.didUpdatePeerListSynchronously(peers)
        }
    }

    func didUpdatePeerListSynchronously(_ peers: [PeerID]) {
        handlePeerListUpdate(peers)
    }
}

private extension ChatPeerListCoordinator {
    @MainActor
    func handlePeerListUpdate(_ peers: [PeerID]) {
        guard let context else { return }
        cleanupStaleUnreadPeerIDs()

        let meshPeers = peers.filter { peerID in
            context.isPeerConnected(peerID) || context.isPeerReachable(peerID)
        }

        handleNetworkAvailability(meshPeers)

        context.updateEncryptionStatusForPeers()

        if context.hasTrackedPrivateChatSelection {
            context.updatePrivateChatPeerIfNeeded()
        }
    }

    @MainActor
    func handleNetworkAvailability(_ meshPeers: [PeerID]) {
        guard let context else { return }
        let currentTime = now()
        let meshPeerSet = Set(meshPeers)

        if meshPeerSet.isEmpty {
            recordEmptyOrDisconnectedTimestamp(&meshEmptySince, at: currentTime)
            recordEmptyOrDisconnectedTimestamp(&noConnectedPeersSince, at: currentTime)
            scheduleNetworkEmptyTimer()
            return
        }

        if hasConfirmedEmptyWhileSuspended(at: currentTime) {
            recentlySeenPeers.removeAll()
            meshWasEmpty = true
            meshEmptySince = nil
            noConnectedPeersSince = nil
            lastConsumedEmptyIntervalReconnectedAt = context.meshLastCompletedEmptyInterval?.reconnectedAt
            SecureLogger.debug(
                "⏳ Mesh empty confirmed by elapsed wall-clock time — notification state reset",
                category: .session
            )
        }

        meshEmptySince = nil
        invalidateNetworkEmptyTimer()

        let hasConnectedPeer = meshPeers.contains { context.isPeerConnected($0) }
        if hasConnectedPeer {
            noConnectedPeersSince = nil
        } else {
            recordEmptyOrDisconnectedTimestamp(&noConnectedPeersSince, at: currentTime)
        }

        let newPeers = meshPeerSet.subtracting(recentlySeenPeers)
        // Record every sighted peer even when no notification fires. A peer
        // first seen during the cooldown (or while already meshed) must not
        // still count as "new" at some later peer-list event — that re-fired
        // the notification while devices sat idle and connected.
        recentlySeenPeers.formUnion(meshPeerSet)

        let cameFromEmpty = meshWasEmpty
        meshWasEmpty = false
        if cameFromEmpty, let interval = context.meshLastCompletedEmptyInterval {
            lastConsumedEmptyIntervalReconnectedAt = interval.reconnectedAt
        }

        guard cameFromEmpty, !newPeers.isEmpty else { return }

        if currentTime.timeIntervalSince(lastNetworkNotificationTime) >= notificationCooldownSeconds {
            lastNetworkNotificationTime = currentTime
            context.notifyNetworkAvailable(peerCount: meshPeers.count)
            SecureLogger.info(
                "👥 Sent bitchatters nearby notification for \(meshPeers.count) mesh peers (new: \(newPeers.count))",
                category: .session
            )
        }

        scheduleNetworkResetTimer()
    }

    private func recordEmptyOrDisconnectedTimestamp(_ slot: inout Date?, at currentTime: Date) {
        if let existing = slot {
            if currentTime < existing {
                slot = currentTime
            }
        } else {
            slot = currentTime
        }
    }

    private func hasConfirmedEmptyWhileSuspended(at currentTime: Date) -> Bool {
        guard !meshWasEmpty else { return false }
        if let emptySince = meshEmptySince,
           currentTime.timeIntervalSince(emptySince) >= emptyConfirmationSeconds {
            return true
        }
        if let disconnectedSince = noConnectedPeersSince,
           currentTime.timeIntervalSince(disconnectedSince) >= disconnectedReachabilityGraceSeconds {
            return true
        }
        if let transportDisconnectedAt = context?.meshLastDisconnectedAt,
           currentTime.timeIntervalSince(transportDisconnectedAt) >= disconnectedReachabilityGraceSeconds {
            return true
        }
        if let completedEmpty = context?.meshLastCompletedEmptyInterval,
           completedEmpty.reconnectedAt != lastConsumedEmptyIntervalReconnectedAt,
           completedEmpty.duration >= disconnectedReachabilityGraceSeconds {
            return true
        }
        return false
    }

    @MainActor
    func cleanupStaleUnreadPeerIDs() {
        guard let context else { return }
        var currentPeerIDs: Set<PeerID> = []
        currentPeerIDs.reserveCapacity(context.unifiedPeers.count * 2 + context.unifiedFavorites.count)
        func insertStableAlias(for peer: BitchatPeer) {
            if peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                currentPeerIDs.insert(PeerID(hexData: peer.noisePublicKey))
            }
        }
        for peer in context.unifiedPeers {
            currentPeerIDs.insert(peer.peerID)
            insertStableAlias(for: peer)
        }
        for peer in context.unifiedFavorites {
            if peer.peerID.prefix == .empty && peer.peerID.isNoiseKeyHex {
                currentPeerIDs.insert(peer.peerID)
            }
            insertStableAlias(for: peer)
        }
        let staleIDs = context.unreadPrivateMessages.subtracting(currentPeerIDs)

        guard !staleIDs.isEmpty else {
            context.cleanupOldReadReceipts()
            return
        }

        var idsToRemove: [PeerID] = []

        for staleID in staleIDs {
            if staleID.isGroup {
                continue
            }

            if !context.privateMessages(for: staleID).isEmpty {
                continue
            }

            idsToRemove.append(staleID)
            context.markPrivateChatRead(staleID)
        }

        if !idsToRemove.isEmpty {
            SecureLogger.debug("🧹 Cleaned up \(idsToRemove.count) stale unread peer IDs", category: .session)
        }

        context.cleanupOldReadReceipts()
    }

    @MainActor
    func scheduleOneShotTimer(
        interval: TimeInterval,
        handler: @escaping @MainActor @Sendable (ChatPeerListCoordinator) -> Void
    ) -> Timer {
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                handler(self)
            }
        }
        timer.tolerance = min(2.0, interval * 0.1)
        return timer
    }

    @MainActor
    func resetNotificationStateIfMeshEmpty(resetLog: String, skipLog: (Int) -> String) {
        guard let context else { return }
        let activeMeshPeerCount = context.activeMeshPeerCount()
        if activeMeshPeerCount == 0 {
            recentlySeenPeers.removeAll()
            meshWasEmpty = true
            meshEmptySince = nil
            noConnectedPeersSince = nil
            SecureLogger.debug(resetLog, category: .session)
        } else {
            SecureLogger.debug(skipLog(activeMeshPeerCount), category: .session)
        }
    }

    @MainActor
    func scheduleNetworkResetTimer() {
        networkResetTimer?.invalidate()
        networkResetTimer = scheduleOneShotTimer(interval: networkResetGraceSeconds) { coordinator in
            coordinator.resetNotificationStateIfMeshEmpty(
                resetLog: "⏱️ Network notification window reset after quiet period",
                skipLog: { "⏱️ Skipped network notification reset; still seeing \($0) mesh peers" }
            )
            coordinator.networkResetTimer = nil
        }
    }

    @MainActor
    func scheduleNetworkEmptyTimer() {
        guard networkEmptyTimer == nil else { return }
        networkEmptyTimer = scheduleOneShotTimer(interval: emptyConfirmationSeconds) { coordinator in
            coordinator.resetNotificationStateIfMeshEmpty(
                resetLog: "⏳ Mesh empty — notification state reset after confirmation",
                skipLog: { "⏳ Mesh empty timer cancelled; \($0) mesh peers detected again" }
            )
            coordinator.networkEmptyTimer = nil
        }
        SecureLogger.debug("⏳ Mesh empty — waiting before resetting notification state", category: .session)
    }

    @MainActor
    func invalidateNetworkEmptyTimer() {
        guard networkEmptyTimer != nil else { return }
        networkEmptyTimer?.invalidate()
        networkEmptyTimer = nil
    }
}
