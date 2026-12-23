import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

// MARK: - GossipSyncManager Delegate
extension BLEService: GossipSyncManager.Delegate {
    // Gossip calls arrive on the manager's own serial queue; sends read
    // the engine-owned bindings, so they enter an engine slot. The sync
    // hop is safe: mesh.sync sits above the engine in the sync order —
    // production engine code only ever queue.async's into the manager
    // (the queue.sync helpers are DEBUG test entry points that run on
    // test threads), so no reverse edge exists.
    func sendPacket(_ packet: BitchatPacket) {
        onEngine {
            broadcastPacket(packet)
        }
    }

    func sendPacket(to peerID: PeerID, packet: BitchatPacket) {
        onEngine {
            _ = sendPacketDirected(packet, to: peerID)
        }
    }

    func signPacketForBroadcast(_ packet: BitchatPacket) -> BitchatPacket {
        return noiseService.signPacket(packet) ?? packet
    }
    
    func getConnectedPeers() -> [PeerID] {
        return onEngine {
            peerRegistry.connectedPeerIDs
        }
    }

    func hasSyncTargets() -> Bool {
        readLinkState(\.hasActiveLinks)
    }
}

// MARK: - BLELinkLayerDelegate

extension BLEService: BLELinkLayerDelegate {
    func linkLayer(_ linkLayer: BLELinkLayer, didEmit event: BLELinkEvent) {
        emitLinkEvent(event)
    }

    func linkLayer(_ linkLayer: BLELinkLayer, didUpdateBluetoothState state: CBManagerState) {
        emitTransportEvent(.bluetoothStateUpdated(state))
    }

    func linkLayer(
        _ linkLayer: BLELinkLayer,
        didBecomeReadyForPostSubscribeAnnounce sendAnnounce: Bool,
        afterDelay delay: TimeInterval?
    ) {
        if let delay {
            engineScheduler.schedule(after: delay) { [weak self] in
                if sendAnnounce {
                    self?.sendAnnounce(forceSend: true)
                }
                self?.flushDirectedSpool()
            }
        } else {
            if sendAnnounce {
                self.sendAnnounce(forceSend: true)
            }
            flushDirectedSpool()
        }
    }

    func linkLayer(
        _ linkLayer: BLELinkLayer,
        didRunMaintenance plan: BLEMaintenancePlan,
        hasActiveLinks: Bool,
        hasNoPeers: Bool,
        now: Date
    ) {
        if plan.shouldSendAnnounce && hasActiveLinks {
            sendAnnounce(forceSend: true)
        }
        if !hasNoPeers || meshTopology.hasRemoteNodes(excluding: myPeerID.routingData) {
            checkPeerConnectivity()
        }
        if plan.shouldRunCleanup {
            performCleanup(now: now)
        }
        if plan.shouldFlushDirectedSpool && hasActiveLinks {
            flushDirectedSpool()
        }
    }

    func linkLayerDidRequestConnectivityCheck(_ linkLayer: BLELinkLayer) {
        checkPeerConnectivity()
    }

    func linkLayerIsPanicSuspended(_ linkLayer: BLELinkLayer) -> Bool {
        isPanicSuspended
    }

    #if os(iOS)
    func linkLayerIsAppActive(_ linkLayer: BLELinkLayer) -> Bool {
        isAppActive
    }

    func linkLayer(_ linkLayer: BLELinkLayer, didRequestBluetoothStatusLog context: String) {
        logBluetoothStatus(context)
    }
    #endif

    func linkLayerPeerSummary(_ linkLayer: BLELinkLayer) -> (connected: Int, known: Int, isEmpty: Bool) {
        peerRegistry.read { (connected: $0.connectedCount, known: $0.count, isEmpty: $0.isEmpty) }
    }

    func linkLayerLocalPeerID(_ linkLayer: BLELinkLayer) -> PeerID {
        myPeerID
    }

    func linkLayerAnnounceElapsed(_ linkLayer: BLELinkLayer, since now: Date) -> TimeInterval {
        announceThrottle.elapsed(since: now)
    }

    func linkLayer(_ linkLayer: BLELinkLayer, isCurrentPanicLifecycleGeneration generation: UInt64) -> Bool {
        isCurrentPanicLifecycleGeneration(generation)
    }

    #if DEBUG && os(iOS)
    func linkLayerCachedBackgroundTimeRemaining(_ linkLayer: BLELinkLayer) -> TimeInterval {
        cachedBackgroundTimeRemaining
    }
    #endif

    /// Engine half of a peripheral-link teardown: retires the link's Noise
    /// proof and revalidation epoch, and its binding — repairing the peer's
    /// preferred link onto a connected survivor, preferring a writable one
    /// (a link mid-service-rediscovery would strand directed sends until
    /// its characteristic comes back). Returns the peer that owned the
    /// binding. Engine-confined.
    @discardableResult
    func retirePeripheralLinkIdentity(_ peripheralID: String) -> PeerID? {
        linkAuth.retireLink(.peripheral(peripheralID))
        return linkBindings.peripheralRemoved(peripheralID) { remaining in
            let alive = readLinkState { store in
                remaining.compactMap { uuid -> (uuid: String, writable: Bool)? in
                    guard let state = store.state(forPeripheralID: uuid),
                          state.isConnected else { return nil }
                    return (uuid, state.characteristic != nil)
                }
            }
            return (alive.first(where: \.writable) ?? alive.first)?.uuid
        }
    }

    /// Binds only live physical links, preserving the store-era guard that
    /// a binding can never precede its link (a lost race against a
    /// concurrent physical removal is healed by that removal's queued
    /// identity retirement). Engine-confined.
    func bindPeripheralLink(_ peripheralUUID: String, to peerID: PeerID) {
        guard readLinkState({ $0.state(forPeripheralID: peripheralUUID) }) != nil else { return }
        linkBindings.bindPeripheral(peripheralUUID, to: peerID)
    }

    /// Whether the peer holds a live direct link in either role: bindings
    /// (engine) joined against physical liveness (readLinkState).
    /// Engine-confined.
    func directLinkState(for peerID: PeerID) -> BLEDirectLinkState {
        let hasPeripheral = linkBindings.preferredPeripheralUUID(for: peerID)
            .flatMap { uuid in readLinkState { $0.state(forPeripheralID: uuid)?.isConnected } } ?? false
        return BLEDirectLinkState(
            hasPeripheral: hasPeripheral,
            hasCentral: linkBindings.hasCentral(boundTo: peerID)
        )
    }
}


// MARK: - Private Media Deletion

extension BLEService: PrivateMediaDeletionPersisting {
    @MainActor
    func persistDeletedPrivateMedia(
        messageIDs: [String],
        payloadRelativePaths: [String: String],
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let fileStore = incomingFileStore
        messageQueue.async {
            let persisted = fileStore.commitPrivateMediaDeletion(
                messageIDs: messageIDs,
                payloadRelativePaths: payloadRelativePaths
            )
            Task { @MainActor in
                completion(persisted)
            }
        }
    }

    @MainActor
    func removeLegacyPrivateMediaPayload(relativePath: String) {
        let fileStore = incomingFileStore
        messageQueue.async {
            fileStore.removeLegacyIncomingFile(relativePath: relativePath)
        }
    }
}
