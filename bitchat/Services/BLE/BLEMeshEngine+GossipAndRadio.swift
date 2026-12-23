import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

// MARK: - GossipSyncManager Delegate
extension BLEMeshEngine: GossipSyncManager.Delegate {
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

extension BLEMeshEngine: BLELinkLayerDelegate {
    func linkLayerDidEmit(_ event: BLELinkEvent) {
        emitLinkEvent(event)
    }

    func linkLayerDidUpdateBluetoothState(_ state: CBManagerState) {
        emitTransportEvent(.bluetoothStateUpdated(state))
    }

    func linkLayerDidBecomeReadyForPostSubscribeAnnounce(
        sendAnnounce: Bool,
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

    func linkLayerDidRunMaintenance(
        plan: BLEMaintenancePlan,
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

    func linkLayerDidRequestConnectivityCheck() {
        checkPeerConnectivity()
    }

    func linkLayerIsPanicSuspended() -> Bool {
        isPanicSuspended
    }

    #if os(iOS)
    func linkLayerIsAppActive() -> Bool {
        isAppActive
    }

    func linkLayerDidRequestBluetoothStatusLog(context: String) {
        onRequestBluetoothStatusLog?(context)
    }
    #endif

    func linkLayerPeerSummary() -> (connected: Int, known: Int, isEmpty: Bool) {
        peerRegistry.read { (connected: $0.connectedCount, known: $0.count, isEmpty: $0.isEmpty) }
    }

    func linkLayerLocalPeerID() -> PeerID {
        myPeerID
    }

    func linkLayerAnnounceElapsed(since now: Date) -> TimeInterval {
        announceThrottle.elapsed(since: now)
    }

    func linkLayerIsCurrentPanicLifecycleGeneration(_ generation: UInt64) -> Bool {
        isCurrentPanicLifecycleGeneration(generation)
    }

    #if DEBUG && os(iOS)
    func linkLayerCachedBackgroundTimeRemaining() -> TimeInterval {
        cachedBackgroundTimeRemaining
    }
    #endif

    /// Engine half of a peripheral-link teardown: retires the link's Noise
    /// proof and revalidation epoch, and its binding — repairing the peer's
    /// preferred link onto a connected survivor, preferring an authenticated,
    /// writable, most-recently-connected link (a link mid-service-rediscovery
    /// would strand directed sends until its characteristic comes back).
    /// Returns the peer that owned the binding. Engine-confined.
    @discardableResult
    func retirePeripheralLinkIdentity(_ peripheralID: String) -> PeerID? {
        linkAuth.retireLink(.peripheral(peripheralID))
        let owner = linkBindings.peer(forPeripheralID: peripheralID)
        return linkBindings.peripheralRemoved(peripheralID) { remaining in
            guard let owner else { return nil }
            return BLELinkBindings.choosePreferredCandidateUUID(
                from: connectedPeripheralCandidates(for: remaining, peerID: owner)
            )
        }
    }

    /// Snapshots physically connected peripheral candidates among `uuids`,
    /// tagged with their engine-owned Noise link authentication state for
    /// `peerID`. Engine-confined.
    func connectedPeripheralCandidates(
        for uuids: [String],
        peerID: PeerID
    ) -> [BLELinkBindings.PeripheralCandidate] {
        guard !uuids.isEmpty else { return [] }
        #if DEBUG
        if let snapshot = linkLayer._test_connectedPeripheralSnapshot {
            return uuids.compactMap { uuid in
                guard let meta = snapshot(uuid) else { return nil }
                return BLELinkBindings.PeripheralCandidate(
                    uuid: uuid,
                    isWritable: meta.isWritable,
                    lastConnectedAt: meta.lastConnectedAt,
                    isAuthenticated: linkAuth.isAuthenticated(.peripheral(uuid), for: peerID)
                )
            }
        }
        #endif
        let physical = readLinkState { store in
            uuids.compactMap { uuid -> (uuid: String, isWritable: Bool, lastConnectedAt: Date?)? in
                guard let state = store.state(forPeripheralID: uuid),
                      state.isConnected else { return nil }
                return (uuid, state.characteristic != nil, state.lastConnectedAt)
            }
        }
        return physical.map { item in
            BLELinkBindings.PeripheralCandidate(
                uuid: item.uuid,
                isWritable: item.isWritable,
                lastConnectedAt: item.lastConnectedAt,
                isAuthenticated: linkAuth.isAuthenticated(.peripheral(item.uuid), for: peerID)
            )
        }
    }

    /// Binds only live physical links, preserving the store-era guard that
    /// a binding can never precede its link (a lost race against a
    /// concurrent physical removal is healed by that removal's queued
    /// identity retirement). Engine-confined.
    func bindPeripheralLink(_ peripheralUUID: String, to peerID: PeerID) {
        #if DEBUG
        if let snapshot = linkLayer._test_connectedPeripheralSnapshot {
            guard snapshot(peripheralUUID) != nil else { return }
            linkBindings.bindPeripheral(peripheralUUID, to: peerID)
            return
        }
        #endif
        guard readLinkState({ $0.state(forPeripheralID: peripheralUUID) }) != nil else { return }
        linkBindings.bindPeripheral(peripheralUUID, to: peerID)
    }

    /// Whether the peer holds a live direct link in either role: bindings
    /// (engine) joined against physical liveness (readLinkState).
    /// Engine-confined.
    func directLinkState(for peerID: PeerID) -> BLEDirectLinkState {
        let hasPeripheral: Bool
        if let uuid = linkBindings.preferredPeripheralUUID(for: peerID) {
            #if DEBUG
            if let snapshot = linkLayer._test_connectedPeripheralSnapshot {
                hasPeripheral = snapshot(uuid) != nil
            } else {
                hasPeripheral = readLinkState { $0.state(forPeripheralID: uuid)?.isConnected } ?? false
            }
            #else
            hasPeripheral = readLinkState { $0.state(forPeripheralID: uuid)?.isConnected } ?? false
            #endif
        } else {
            hasPeripheral = false
        }
        return BLEDirectLinkState(
            hasPeripheral: hasPeripheral,
            hasCentral: linkBindings.hasCentral(boundTo: peerID)
        )
    }
}


// MARK: - Private Media Deletion

extension BLEMeshEngine: PrivateMediaDeletionPersisting {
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
