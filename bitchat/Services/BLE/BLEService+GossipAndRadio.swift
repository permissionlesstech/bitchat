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

// MARK: - Radio controller integration

extension BLEService: BLERadioControllerDelegate {
    func radioIsPanicSuspended() -> Bool {
        isPanicSuspended
    }

    func radioIsAppActive() -> Bool {
        #if os(iOS)
        return isAppActive
        #else
        return true
        #endif
    }

    func radioTearDownPeripheralLink(_ peripheralID: String) {
        // bleQueue (the controller's queue): physical discard now, identity
        // retirement via the port.
        discardPeripheralLinkPhysical(peripheralID)
        emitLinkEvent(.peripheralLinkEnded(peripheralID: peripheralID, runPeerBookkeeping: false))
    }

    func radioDidQueueConnectionCandidate() {
        wakeMaintenanceCadenceIfNeeded()
    }

    func radioAdoptConnectedPeripheral(_ peripheral: CBPeripheral) {
        guard !isPanicSuspended else {
            cancelPeripheralConnectionIfPoweredOn(peripheral, expected: true)
            return
        }
        let peripheralID = peripheral.identifier.uuidString
        if let existing = linkStateStore.state(forPeripheralID: peripheralID), existing.isConnected {
            return
        }
        extendBackgroundWakeIfNeeded(reason: "adopt-connected")
        peripheral.delegate = self
        linkStateStore.markConnected(peripheral)
        radio.updateScanOptionsIfNeeded()
        wakeMaintenanceCadenceIfNeeded()
        serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)
        radio.recordConnectionSuccess(peripheralID: peripheralID)
        SecureLogger.info("♻️ Adopted already-connected peripheral link=p:\(peripheralID.prefix(8))…", category: .ble)
        peripheral.discoverServices([BLEService.serviceUUID])
    }

    /// bleQueue half of a peripheral-link teardown: the link's write
    /// backpressure and its physical link-state entry. Identity retirement
    /// (proof, epoch, binding repair) rides a separate engine hop —
    /// `retirePeripheralLinkIdentity`. bleQueue-confined.
    func discardPeripheralLinkPhysical(_ peripheralID: String) {
        pendingPeripheralWrites.discardAll(for: peripheralID)
        linkStateStore.removePeripheral(peripheralID)
    }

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
        if let snapshot = _test_connectedPeripheralSnapshot {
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
        if let snapshot = _test_connectedPeripheralSnapshot {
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
            if let snapshot = _test_connectedPeripheralSnapshot {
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
