import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation
#if os(iOS)
import UIKit
#endif

// MARK: - Private Helpers

enum TransportEventDeliveryOutcome: Equatable {
    /// A synchronous sink inserted the message and revalidation succeeded.
    case accepted
    /// A supported plain delegate was invoked, but insertion cannot be
    /// confirmed synchronously.
    case invokedUnconfirmed
    /// No sink accepted the event, or receipt revalidation rejected it.
    case rejected
}

extension BLEService {
    
    /// Notify UI on the MainActor to satisfy Swift concurrency isolation
    func notifyUI(_ block: @escaping @MainActor @Sendable () -> Void) {
        // Capture the panic lifecycle before queueing the MainActor hop. A
        // receive callback can enqueue UI delivery immediately before panic
        // clears application state; rechecking here prevents that stale work
        // from repopulating the wiped conversation store afterward.
        guard let generation = capturePanicLifecycleGeneration() else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(generation) else {
                return
            }
            block()
        }
    }

    func emitTransportEvent(
        _ event: TransportEvent,
        shouldDeliver: (@Sendable () -> Bool)? = nil,
        completion: (@Sendable () -> Void)? = nil,
        finalization: (@Sendable (TransportEventDeliveryOutcome) -> Void)? = nil
    ) {
        guard let generation = capturePanicLifecycleGeneration() else {
            Task { @MainActor in
                finalization?(.rejected)
            }
            return
        }
        Task { @MainActor [weak self] in
            var outcome = TransportEventDeliveryOutcome.rejected
            defer { finalization?(outcome) }
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(generation),
                  shouldDeliver?() ?? true else {
                return
            }
            switch self.deliverTransportEvent(event) {
            case .rejected:
                return
            case .invokedUnconfirmed:
                outcome = .invokedUnconfirmed
                return
            case .accepted:
                break
            }
            guard self.isCurrentPanicLifecycleGeneration(generation),
                  shouldDeliver?() ?? true else {
                return
            }
            outcome = .accepted
            completion?()
        }
    }

    /// Delivers a transport event to the installed delegates and reports
    /// whether acceptance was confirmed.
    ///
    /// For `.messageReceived`, returns `true` only when a
    /// `SynchronousMessageTransportEventDelegate` synchronously confirmed
    /// acceptance of the message (duplicates count as accepted). Returns
    /// `false` when acceptance cannot be confirmed: the sink blocked the
    /// message, the content was empty, or only a non-synchronous delegate is
    /// installed so delivery happens without confirmation. Downstream logic
    /// MUST NOT treat `false` as safe to acknowledge — a `false` return
    /// means do not ACK.
    ///
    /// For all other events, returns `true` when any delegate received the
    /// event and `false` when no delegate is installed.
    @MainActor
    @discardableResult
    func deliverTransportEvent(
        _ event: TransportEvent
    ) -> TransportEventDeliveryOutcome {
        guard let eventDelegate else { return .rejected }
        if case .messageReceived(let message) = event {
            if let synchronousDelegate =
                eventDelegate as? SynchronousMessageTransportEventDelegate {
                return synchronousDelegate
                    .didReceiveTransportMessageSynchronously(message)
                    ? .accepted
                    : .rejected
            }
            eventDelegate.didReceiveTransportEvent(event)
            return .invokedUnconfirmed
        }

        eventDelegate.didReceiveTransportEvent(event)
        return .accepted
    }

    func logBluetoothStatus(_ context: String) {
        scheduleBluetoothStatusSample(after: 0, context: context)
    }

    // periphery:ignore - invoked from iOS lifecycle and state-restoration paths
    func scheduleBluetoothStatusSample(after delay: TimeInterval, context: String) {
        #if DEBUG
        #if os(iOS)
        // Sample the main-actor background budget first (async hop, never a
        // sync wait), then log from bleQueue off the cache — bleQueue must
        // never block on main (see captureBluetoothStatus).
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshCachedBackgroundTimeRemaining()
                self.bleQueue.async { self.captureBluetoothStatus(context: context) }
            }
        }
        #else
        bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.captureBluetoothStatus(context: context)
        }
        #endif
        #endif
    }

    #if DEBUG && os(iOS)
    /// Main thread only (reads main-actor UIApplication state).
    func refreshCachedBackgroundTimeRemaining() {
        dispatchPrecondition(condition: .onQueue(.main))
        let seconds = MainActor.assumeIsolated {
            UIApplication.shared.backgroundTimeRemaining
        }
        backgroundTimeLock.lock()
        _cachedBackgroundTimeRemaining = seconds
        backgroundTimeLock.unlock()
    }
    #endif

    #if DEBUG
    // periphery:ignore - invoked from scheduleBluetoothStatusSample
    func captureBluetoothStatus(context: String) {
        assert(DispatchQueue.getSpecific(key: bleQueueKey) != nil, "captureBluetoothStatus must run on bleQueue")

        let centralState = centralManager?.state ?? .unknown
        let isScanning = centralManager?.isScanning ?? false
        let peripheralState = peripheralManager?.state ?? .unknown
        let isAdvertising = peripheralManager?.isAdvertising ?? false

        let candidateCount = radio.candidateCount
        let peerSummary = peerRegistry.read {
            (
                connected: $0.connectedCount,
                known: $0.count,
                candidates: candidateCount
            )
        }

        #if os(iOS)
        // INVARIANT: bleQueue must NEVER sync-dispatch to the main thread.
        // The main actor sync-waits on bleQueue along the send paths
        // (readLinkState), so a main.sync here completes an ABBA deadlock —
        // field-verified as a permanent freeze when a courier-drop storm put
        // an ack send (main → bleQueue.sync) up against a status capture
        // (bleQueue → main.sync). backgroundTimeRemaining is main-actor
        // state, so it is sampled on main and cached.
        let backgroundSeconds = cachedBackgroundTimeRemaining
        let backgroundDescriptor: String
        if backgroundSeconds == .greatestFiniteMagnitude {
            backgroundDescriptor = " bgRemaining=∞"
        } else {
            backgroundDescriptor = String(format: " bgRemaining=%.1fs", backgroundSeconds)
        }
        let appPhase = isAppActive ? "foreground" : "background"
        #else
        let backgroundDescriptor = ""
        let appPhase = "foreground"
        #endif

        SecureLogger.info(
            "📊 BLE status [\(context)]: phase=\(appPhase) central=\(centralState) scanning=\(isScanning) peripheral=\(peripheralState) advertising=\(isAdvertising) connected=\(peerSummary.connected) known=\(peerSummary.known) candidates=\(peerSummary.candidates)\(backgroundDescriptor)",
            category: .ble
        )
    }
    #endif

    func routingData(for peerID: PeerID) -> Data? {
        peerID.toShort().routingData
    }

    func refreshLocalTopology() {
        meshTopology.updateNeighbors(
            for: myPeerIDData,
            neighbors: peerRegistry.connectedRoutingData,
            isLocal: true
        )
    }

    func computeRoute(to peerID: PeerID) -> [Data]? {
        // Version-gated: every hop and the recipient must have been observed
        // speaking v2, since a v1-only node drops v2 frames on decode.
        meshTopology.computeRoute(
            from: myPeerIDData,
            to: routingData(for: peerID),
            maxHops: TransportConfig.bleSourceRouteMaxIntermediateHops,
            requiringVersion: 2
        )
    }

    func applyRouteIfAvailable(_ packet: BitchatPacket, to recipient: PeerID) -> BitchatPacket {
        let route = BLESourceRouteOriginationPolicy.route(
            for: packet,
            to: recipient,
            localPeerIDData: myPeerIDData,
            isRecipientConnected: { self.isPeerConnected($0) },
            shouldAttemptRoute: { peer in
                onEngine {
                    self.sourceRouteFailures.shouldAttemptRoute(to: peer)
                }
            },
            computeRoute: { self.computeRoute(to: $0) }
        )
        guard let route else { return packet }
        // Create new packet with route applied and version upgraded to 2
        let routedPacket = BitchatPacket(
            type: packet.type,
            senderID: packet.senderID,
            recipientID: packet.recipientID,
            timestamp: packet.timestamp,
            payload: packet.payload,
            signature: nil,
            ttl: packet.ttl,
            version: 2,
            route: route
        )
        let finalPacket: BitchatPacket
        if packet.signature != nil {
            // Re-sign only packets that originally carried an Ed25519 signature;
            // unsigned frames (`noiseEncrypted`, `noiseHandshake`, `ping`, `pong`)
            // stay unsigned to avoid wasting 64B of BLE MTU.
            guard let signedPacket = noiseService.signPacket(routedPacket) else {
                SecureLogger.error("❌ Failed to re-sign packet with route", category: .security)
                return packet
            }
            finalPacket = signedPacket
        } else {
            finalPacket = routedPacket
        }
        onEngine {
            sourceRouteFailures.noteRoutedSend(to: recipient)
        }
        return finalPacket
    }

    func routingPeer(from data: Data) -> PeerID? {
        PeerID(routingData: data)
    }

    // MARK: Link capability snapshots
    // Physical link state is bleQueue-owned; the engine (and main) may
    // sync-read it here. The bindings half of a combined view comes from
    // the engine-owned identity domain directly.

    func readLinkState<T>(_ body: (BLELinkStateStore) -> T) -> T {
        if DispatchQueue.getSpecific(key: bleQueueKey) != nil {
            return body(linkStateStore)
        } else {
            return bleQueue.sync { body(linkStateStore) }
        }
    }

    /// Snapshots both physical link tables and the peripheral characteristic in
    /// a single `bleQueue.sync` hop alongside the engine's central-UUID bindings.
    /// Engine-confined.
    func snapshotAllLinks() -> (
        peripheralStates: [BLEPeripheralLinkState],
        centralSnapshot: BLESubscribedCentralSnapshot,
        characteristic: CBMutableCharacteristic?
    ) {
        let (peripherals, centrals, localCharacteristic) = readLinkState {
            ($0.peripheralStates, $0.subscribedCentrals, self.characteristic)
        }
        return (
            peripheralStates: peripherals,
            centralSnapshot: BLESubscribedCentralSnapshot(
                centrals: centrals,
                peerIDsByCentralUUID: linkBindings.centralPeersByUUID
            ),
            characteristic: localCharacteristic
        )
    }

    /// Snapshots a single peer's preferred peripheral and subscribed central
    /// in a single `bleQueue.sync` hop. Engine-confined.
    func snapshotDirectLinks(for peerID: PeerID) -> (peripheralState: BLEPeripheralLinkState?, central: CBCentral?) {
        let preferredPeripheralUUID = linkBindings.preferredPeripheralUUID(for: peerID)
        let centralPeerBindings = linkBindings.centralPeersByUUID
        let (peripheralState, centrals) = readLinkState { store in
            (
                preferredPeripheralUUID.flatMap { store.state(forPeripheralID: $0) },
                store.subscribedCentrals
            )
        }
        let centralSnapshot = BLESubscribedCentralSnapshot(
            centrals: centrals,
            peerIDsByCentralUUID: centralPeerBindings
        )
        return (peripheralState, centralSnapshot.central(for: peerID))
    }
    
    // MARK: Helpers: IDs, selection, and write backpressure
    
    func writeOrEnqueue(_ data: Data, to peripheral: CBPeripheral, characteristic: CBCharacteristic, priority: BLEOutboundWritePriority) {
        // BLE operations run on bleQueue; keep queue affinity
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            let uuid = peripheral.identifier.uuidString
            if peripheral.canSendWriteWithoutResponse {
                peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
            } else {
                let result = self.pendingPeripheralWrites.enqueue(
                    data: data,
                    for: uuid,
                    priority: priority,
                    capBytes: TransportConfig.blePendingWriteBufferCapBytes
                )

                switch result {
                case .oversized(let bytes):
                    SecureLogger.warning("⚠️ Dropping oversized write chunk (\(bytes)B) for peripheral \(uuid)", category: .ble)
                case let .enqueued(trimmedBytes, remainingBytes) where trimmedBytes > 0:
                    SecureLogger.warning("📉 Trimmed pending write buffer for \(uuid) by \(trimmedBytes)B to \(remainingBytes)B", category: .ble)
                case .enqueued:
                    break
                }
            }
        }
    }

    /// Writes immediately or synchronously admits the packet to this
    /// peripheral's bounded retry queue. Unlike `writeOrEnqueue`, the return
    /// value distinguishes a retained queue item from one rejected or trimmed
    /// immediately, which lets durable courier state commit truthfully.
    ///
    /// The authenticated-link eligibility check runs on the engine (which
    /// owns bindings and rebinds, so it is serialized against identity
    /// changes by construction); only the physical admission hops to
    /// `bleQueue`.
    func writeOrEnqueueIfAccepted(
        _ data: Data,
        to peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        priority: BLEOutboundWritePriority,
        requiredAuthenticatedPeer: PeerID?
    ) -> Bool {
        let uuid = peripheral.identifier.uuidString
        if let peerID = requiredAuthenticatedPeer {
            let link = BLEIngressLinkID.peripheral(uuid)
            guard linkBindings.peer(forPeripheralID: uuid) == peerID,
                  linkAuth.isAuthenticated(link, for: peerID) else {
                return false
            }
        }
        let accept = { [self] in
            guard let state = linkStateStore.state(forPeripheralID: uuid),
                  state.isConnected,
                  state.characteristic?.uuid == characteristic.uuid else {
                return false
            }

            if peripheral.canSendWriteWithoutResponse {
                peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
                return true
            }

            let attempt = pendingPeripheralWrites.enqueueReportingAcceptance(
                data: data,
                for: uuid,
                priority: priority,
                capBytes: TransportConfig.blePendingWriteBufferCapBytes
            )
            switch attempt.result {
            case .oversized(let bytes):
                SecureLogger.warning("⚠️ Rejecting oversized write chunk (\(bytes)B) for peripheral \(uuid)", category: .ble)
            case let .enqueued(trimmedBytes, remainingBytes) where trimmedBytes > 0:
                SecureLogger.warning("📉 Trimmed pending write buffer for \(uuid) by \(trimmedBytes)B to \(remainingBytes)B", category: .ble)
            case .enqueued:
                break
            }
            return attempt.accepted
        }

        if DispatchQueue.getSpecific(key: bleQueueKey) != nil {
            return accept()
        }
        return bleQueue.sync(execute: accept)
    }

    func drainPendingWrites(for peripheral: CBPeripheral) {
        let uuid = peripheral.identifier.uuidString
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isPanicSuspended else { return }
            guard let state = self.linkStateStore.state(forPeripheralID: uuid), let ch = state.characteristic else { return }

            self.pendingPeripheralWrites.drain(for: uuid) { item in
                guard peripheral.canSendWriteWithoutResponse else { return false }
                peripheral.writeValue(item.data, for: ch, type: .withoutResponse)
                return true
            }
        }
    }

    /// Periodically try to drain pending notifications as a backup mechanism
    func drainPendingNotificationsIfPossible() {
        guard !pendingNotifications.isEmpty else { return }
        drainPendingNotifications(logPrefix: "🔄 Periodic drain: sent")
    }

    /// Periodically try to drain pending writes for all connected peripherals
    func drainAllPendingWrites() {
        guard !pendingPeripheralWrites.isEmpty else { return }
        let uuids = pendingPeripheralWrites.peripheralIDs
        for uuid in uuids {
            guard let state = linkStateStore.state(forPeripheralID: uuid), state.isConnected else { continue }
            drainPendingWrites(for: state.peripheral)
        }
    }

    // MARK: Application State Handlers (iOS)

    #if os(iOS)
    @objc func appDidBecomeActive() {
        isAppActive = true
        backgroundWakeCoordinator.endWakeWindow()
        #if DEBUG
        refreshCachedBackgroundTimeRemaining()
        #endif
        // Restart scanning and refresh link-layer state on bleQueue so
        // BLERadioController state stays strictly bleQueue-confined.
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.radio.restartScanning()
            self.ensurePeripheralAdvertisingIfPoweredOn()
            self.radio.cancelStalePendingConnects()
            self.updateMaintenanceCadence(isIdle: false)
        }
        logBluetoothStatus("became-active")
        scheduleBluetoothStatusSample(after: 5.0, context: "active-5s")
        retryPendingIdentityReloadIfNeeded()
        // No Local Name; nothing to refresh for advertising policy
    }

    @objc func appDidEnterBackground() {
        isAppActive = false
        // Acquire a brief background task synchronously on main so iOS does
        // not suspend the process before bleQueue finishes switching scanning,
        // verifying peripheral advertising, and arming pending connects.
        backgroundWakeCoordinator.extendWakeWindow(
            reason: "enter-background",
            duration: TransportConfig.bleBackgroundPrepLeaseSeconds
        )
        #if DEBUG
        refreshCachedBackgroundTimeRemaining()
        #endif
        // Stop foreground duty-cycle and any fragment scan pauses so background
        // scanning is guaranteed active when iOS snapshots restoration state.
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.radio.cancelFragmentScanPauses()
            self.radio.stopDutyCycle()
            self.radio.pruneExpiredPendingConnects()
            self.radio.restartScanning()
            self.ensurePeripheralAdvertisingIfPoweredOn()
            self.radio.armPendingBackgroundConnects(runSynchronouslyIfOnQueue: true)
            let hasNoPeers = self.peerRegistry.read(\.isEmpty)
            let isIdle = self.isCompletelyIdle(
                hasActiveLinks: self.linkStateStore.hasActiveLinks,
                hasNoPeers: hasNoPeers
            )
            self.updateMaintenanceCadence(isIdle: isIdle)
        }
        // Backgrounding may precede a kill; flush the public-history archive
        // outside its 30s maintenance cadence.
        gossipSyncManager?.persistNow()
        logBluetoothStatus("entered-background")
        scheduleBluetoothStatusSample(after: 15.0, context: "background-15s")
        // No Local Name; nothing to refresh for advertising policy
    }
    #elseif os(macOS)
    @objc func appDidBecomeActive() {
        retryPendingIdentityReloadIfNeeded()
    }
    #endif
    
    // MARK: Private Message Handling

    func reportPrivateMessageEncodingFailure(content: String, messageID: String) {
        let reason = PrivateMessagePacket.contentFitsOnWire(content)
            ? String(localized: "content.delivery.reason.send_error", comment: "Failure reason for a generic send error")
            : String(localized: "content.delivery.reason.too_long", defaultValue: "message too long", comment: "Failure reason when a private message exceeds the wire size limit")
        notifyUI { [weak self] in
            self?.deliverTransportEvent(.messageDeliveryStatusUpdated(
                messageID: messageID,
                status: .failed(reason: reason)
            ))
        }
    }

    func cancelPendingPrivateMessage(_ messageID: String, for peerID: PeerID) {
        // FIFO with the router's earlier handoffs, including a send that has
        // yet to run on the engine when another transport reports delivery.
        messageQueue.async { [weak self] in
            self?.pendingNoiseSessionQueues.removePrivateMessage(messageID, for: peerID)
        }
    }

    func sendPrivateMessage(
        _ content: String,
        to recipientID: PeerID,
        messageID: String,
        expiresAt: Date = Date().addingTimeInterval(PrivateMessageRetention.lifetime),
        handoff: PrivateMessageHandoff? = nil
    ) {
        // Hop like sendMessage: the Transport-facing wrappers call this from
        // the main actor (router sends, favorite notifications), and the send
        // path sync-waits on bleQueue for link state.
        if DispatchQueue.getSpecific(key: messageQueueKey) == nil {
            messageQueue.async { [weak self] in
                self?.sendPrivateMessage(
                    content, to: recipientID, messageID: messageID, expiresAt: expiresAt, handoff: handoff
                )
            }
            return
        }
        // Panic suspension blocks all outbound Noise encryption, handshake initiation,
        // and session queueing while the panic wipe transaction is in progress.
        guard !isPanicSuspended, expiresAt >= Date() else { return }
        // Sessions and wire recipient IDs are keyed by the short 16-hex form;
        // callers may pass the full 64-hex noise key (mirrors sendFilePrivate).
        let recipientID = recipientID.toShort()
        SecureLogger.debug("📨 Sending PM to \(recipientID.id.prefix(8))… id=\(messageID.prefix(8))… chars=\(content.count) bytes=\(content.utf8.count)", category: .ble)

        guard PrivateMessagePacket.contentFitsOnWire(content) else {
            SecureLogger.error("Private message is \(content.utf8.count) UTF-8 bytes; the wire limit is \(PrivateMessagePacket.maxContentUTF8Bytes)", category: .ble)
            reportPrivateMessageEncodingFailure(content: content, messageID: messageID)
            return
        }

        // Check if we have an established Noise session
        if noiseService.hasEstablishedSession(with: recipientID) {
            // Encrypt and send
            do {
                guard let messagePayload = BLENoisePayloadFactory.privateMessage(content: content, messageID: messageID) else {
                    SecureLogger.error("Failed to encode private message with TLV")
                    reportPrivateMessageEncodingFailure(content: content, messageID: messageID)
                    return
                }
                
                broadcastPacket(try makeEncryptedNoisePacket(messagePayload, to: recipientID))
                // A live send can race the session-established callback that
                // drains an earlier handoff of the same ID.
                pendingNoiseSessionQueues.removePrivateMessage(messageID, for: recipientID)
                
                // Notify delegate that message was sent
                notifyUI { [weak self] in
                    self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: messageID, status: .sent))
                }
            } catch NoiseSecurityError.rateLimitExceeded {
                schedulePrivateMessageDrain(for: recipientID)
                pendingNoiseSessionQueues.appendPrivateMessage(
                    content: content, messageID: messageID, for: recipientID, expiresAt: expiresAt, handoff: handoff
                )
            } catch {
                SecureLogger.error("Failed to encrypt message: \(error)")
            }
        } else {
            // Queue message for sending after handshake completes
            SecureLogger.debug("🤝 No session with \(recipientID.id.prefix(8))…, initiating handshake and queueing message", category: .ble)
            
            // Queue the message (especially important for favorite notifications)
            pendingNoiseSessionQueues.appendPrivateMessage(
                content: content, messageID: messageID, for: recipientID, expiresAt: expiresAt, handoff: handoff
            )
            
            initiateNoiseHandshake(with: recipientID)
            
            // Notify delegate that message is pending
            notifyUI { [weak self] in
                self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: messageID, status: .sending))
            }
        }
    }
    
    func initiateNoiseHandshake(with peerID: PeerID) {
        let peerID = peerID.toShort()
        let service = noiseService
        do {
            guard let initiation = try service.initiateHandshakeIfNeeded(
                with: peerID,
                retryOnTimeout: true
            ) else {
                return
            }
            messageQueue.async { [weak self, weak service] in
                guard let self,
                      let service,
                      self.noiseService === service,
                      let handshakeData = service.claimHandshakeInitiation(
                        initiation,
                        for: peerID
                      ) else {
                    return
                }
                self.broadcastNoiseHandshake(handshakeData, to: peerID)
            }
        } catch {
            SecureLogger.error("Failed to initiate handshake: \(error)")
        }
    }

    func broadcastNoiseHandshake(_ handshakeData: Data, to peerID: PeerID) {
        let peerID = peerID.toShort()
        let packet = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: myPeerIDData,
            recipientID: Data(hexString: peerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: handshakeData,
            signature: nil,
            ttl: messageTTL
        )
        broadcastPacket(packet)
    }

    /// Starts a wire-compatible ordinary XX reconnect. The manager prepares
    /// the initiator before atomically retiring the cached transport; the
    /// one-shot claim prevents a crossed inbound message from making a stale
    /// message 1 leave after this peer has already become responder.
    func initiateNoiseReconnectHandshake(with peerID: PeerID) {
        let peerID = peerID.toShort()
        let service = noiseService
        do {
            let initiation = try service.initiateReconnectHandshake(
                with: peerID,
                retryOnTimeout: true
            )
            messageQueue.async { [weak self, weak service] in
                guard let self,
                      let service,
                      self.noiseService === service else {
                    return
                }
                self.noteNoiseSessionCleared(for: peerID)
                guard let handshakeData = service.claimHandshakeInitiation(
                          initiation,
                          for: peerID
                      ) else {
                    return
                }
                self.broadcastNoiseHandshake(handshakeData, to: peerID)
            }
        } catch NoiseSessionError.notEstablished {
            initiateNoiseHandshake(with: peerID)
        } catch {
            SecureLogger.error(
                "Failed to initiate ordinary reconnect: \(error)",
                category: .ble
            )
        }
    }
    
    func sendPendingMessagesAfterHandshake(for peerID: PeerID) {
        // Drain and restore failures in a single engine turn. An asynchronous
        // requeue could otherwise bring back a message after cancellation.
        onEngine {
            let peer = peerID.toShort()
            guard let generation = noiseService.sessionGeneration(for: peer) else { return }
            drainPendingPrivateMessages(for: peer, generation: generation)
        }
    }

    /// Session setup and private traffic share the Noise message budget.
    /// Wake once per session and read the live queue so receipts still cancel sends.
    private func schedulePrivateMessageDrain(for peerID: PeerID) {
        guard let generation = noiseService.sessionGeneration(for: peerID),
              pendingNoiseSessionQueues.rateLimitedDrains[peerID]?.generation != generation else { return }
        pendingNoiseSessionQueues.rateLimitedDrains[peerID] = .init(generation: generation)
        engineScheduler.schedule(after: NoiseSecurityConstants.messageRateLimitWindow) { [weak self] in
            guard let self, let drain = self.pendingNoiseSessionQueues.rateLimitedDrains[peerID],
                  drain.generation == generation else { return }
            self.pendingNoiseSessionQueues.rateLimitedDrains.removeValue(forKey: peerID)
            guard !self.isPanicSuspended, self.noiseService.sessionGeneration(for: peerID) == generation,
                  self.noiseService.hasEstablishedSession(with: peerID) else { return }
            self.drainPendingPrivateMessages(for: peerID, generation: generation)
            guard let retry = drain.retryEvicted else { return }
            if self.pendingNoiseSessionQueues.rateLimitedDrains[peerID] != nil {
                self.pendingNoiseSessionQueues.rateLimitedDrains[peerID]?.retryEvicted = retry
            } else {
                self.notifyUI(retry)
            }
        }
    }

    private func drainPendingPrivateMessages(for peerID: PeerID, generation: UUID) {
        let pendingMessages = pendingNoiseSessionQueues.takePrivateMessages(for: peerID)

        guard !pendingMessages.isEmpty else { return }

        SecureLogger.debug("📤 Sending \(pendingMessages.count) pending messages after handshake to \(peerID.id.prefix(8))…", category: .ble)

        // Track failed messages for re-queuing
        var failedMessages: [BLEPendingPrivateMessage] = []

        // Send each pending message directly (we know session is established)
        for (index, message) in pendingMessages.enumerated() where message.expiresAt >= Date() {
            do {
                // Use the same TLV format as normal sends to keep receiver decoding consistent
                guard let messagePayload = BLENoisePayloadFactory.privateMessage(content: message.content, messageID: message.messageID) else {
                    SecureLogger.error("Failed to encode pending private message TLV")
                    reportPrivateMessageEncodingFailure(content: message.content, messageID: message.messageID)
                    continue
                }

                // We're already on messageQueue from the callback
                broadcastPacket(try makeEncryptedNoisePacket(messagePayload, to: peerID))
                message.handoff?.markDrained(in: generation)

                // Notify delegate that message was sent
                notifyUI { [weak self] in
                    self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: message.messageID, status: .sent))
                }

                SecureLogger.debug("✅ Sent pending message id=\(message.messageID.prefix(8))… to \(peerID.id.prefix(8))… after handshake", category: .ble)
            } catch NoiseSecurityError.rateLimitExceeded {
                failedMessages.append(contentsOf: pendingMessages[index...])
                schedulePrivateMessageDrain(for: peerID)
                break
            } catch {
                SecureLogger.error("Failed to send pending message after handshake: \(error)")
                failedMessages.append(message)

                // Notify delegate of failure
                notifyUI { [weak self] in
                    self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: message.messageID, status: .failed(reason: String(localized: "content.delivery.reason.encryption_failed", comment: "Failure reason shown when a message could not be encrypted for the peer"))))
                }
            }
        }

        // Keep the remaining FIFO for the next rate window or handshake.
        if !failedMessages.isEmpty {
            pendingNoiseSessionQueues.prependPrivateMessages(failedMessages, for: peerID)
            SecureLogger.warning("⚠️ Re-queued \(failedMessages.count) failed messages for \(peerID.id.prefix(8))…", category: .ble)
        }
    }
    
    // MARK: Link-event port (bleQueue → engine)

    /// The single upward entry of the link-layer port: the bleQueue side
    /// (CoreBluetooth delegates, radio policy) and the simulated mesh
    /// report everything through here. Frames capture the panic lifecycle
    /// at the handoff; lifecycle events ride plain engine slots (the
    /// panic path clears their state wholesale either way).
    func emitLinkEvent(_ event: BLELinkEvent) {
        if case let .frameDecoded(packet, link, linkDescription) = event {
            ingestDecodedPacket(packet, link: link, linkDescription: linkDescription)
            return
        }
        messageQueue.async { [weak self] in
            self?.handleLinkEvent(event)
        }
    }

    /// Engine-confined consumer of the link-layer port: identity
    /// retirement, survivor repair, and peer-disconnect bookkeeping for
    /// every physical lifecycle transition the link layer reports.
    func handleLinkEvent(_ event: BLELinkEvent) {
        switch event {
        case .frameDecoded:
            // Routed through ingestDecodedPacket by emitLinkEvent; frames
            // never reach the lifecycle switch.
            assertionFailure("frameDecoded must enter via emitLinkEvent")

        case let .peripheralLinkEnded(peripheralID, runPeerBookkeeping):
            let peerID = retirePeripheralLinkIdentity(peripheralID)
            guard runPeerBookkeeping else { return }
            // Peer-disconnect bookkeeping only runs once the peer's last live
            // link is gone; retirement above already repaired the reverse map.
            let peerStillLinked = peerID.map { directLinkState(for: $0).isConnected } ?? false
            if let peerID {
                SecureLogger.info(
                    "📱 Link retired link=p:\(peripheralID.prefix(8))… peer=\(peerID.id.prefix(8))… remainingLink=\(peerStillLinked)",
                    category: .ble
                )
            }
            let disconnectedPeerID = peerStillLinked ? nil : peerID
            if let disconnectedPeerID {
                peerRegistry.mutate { $0.markDisconnected(disconnectedPeerID) }
                refreshLocalTopology()
            }
            publishPeerDisconnectToUI(disconnectedPeerID)

        case let .centralLinkEnded(centralUUID):
            linkAuth.retireLink(.central(centralUUID))
            guard let peerID = linkBindings.centralRemoved(centralUUID) else { return }
            // Only the peer's last link disconnecting counts.
            let hasRemainingLink = !linkBindings.links(to: peerID).isEmpty
            SecureLogger.info(
                "📱 Link retired link=c:\(centralUUID.prefix(8))… peer=\(peerID.id.prefix(8))… remainingLink=\(hasRemainingLink)",
                category: .ble
            )
            guard !hasRemainingLink else { return }
            peerRegistry.mutate { $0.markDisconnected(peerID) }
            refreshLocalTopology()
            publishPeerDisconnectToUI(peerID)

        case let .allPeripheralLinksEnded(peripheralIDs, retireProofsAndNotify):
            handleAllLinksEnded(
                retireProofsAndNotify: retireProofsAndNotify,
                retireLinks: { peripheralIDs.forEach { linkAuth.retireLink(.peripheral($0)) } },
                clearBindings: { linkBindings.clearPeripherals() }
            )

        case let .allCentralLinksEnded(centralUUIDs, retireProofsAndNotify):
            handleAllLinksEnded(
                retireProofsAndNotify: retireProofsAndNotify,
                retireLinks: { centralUUIDs.forEach { linkAuth.retireLink(.central($0)) } },
                clearBindings: { linkBindings.clearCentrals() }
            )
        }
    }

    func publishPeerDisconnectToUI(_ disconnectedPeerID: PeerID?) {
        notifyUI { [weak self] in
            guard let self else { return }
            let currentPeerIDs = self.peerRegistry.peerIDs
            if let disconnectedPeerID {
                self.notifyPeerDisconnectedDebounced(disconnectedPeerID)
            }
            self.requestPeerDataPublish()
            self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
        }
    }

    func handleAllLinksEnded(
        retireProofsAndNotify: Bool,
        retireLinks: () -> Void,
        clearBindings: () -> [PeerID]
    ) {
        guard retireProofsAndNotify else {
            _ = clearBindings()
            return
        }
        retireLinks()
        let peerIDs = clearBindings()
        var disconnectedPeers: [PeerID] = []
        for peerID in peerIDs {
            guard linkBindings.links(to: peerID).isEmpty else { continue }
            peerRegistry.mutate { $0.markDisconnected(peerID) }
            disconnectedPeers.append(peerID)
        }
        if !disconnectedPeers.isEmpty {
            refreshLocalTopology()
        }
        let peersToNotify = disconnectedPeers
        notifyUI { [weak self] in
            guard let self else { return }
            let currentPeerIDs = self.peerRegistry.peerIDs
            for peerID in peersToNotify {
                self.notifyPeerDisconnectedDebounced(peerID)
            }
            self.requestPeerDataPublish()
            self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
        }
    }

    // MARK: Packet Reception

    /// The bleQueue → engine handoff for every frame the link layer
    /// decodes: the radio side hands up (packet, linkID) and all
    /// attribution — binding lookup, spoof rejection, verified-announce
    /// binding, ingress recording — happens on the engine, the queue that
    /// owns the identity domain. Captures the panic lifecycle at the
    /// handoff, like `handleReceivedPacket`.
    ///
    /// Per-link frame order is preserved end to end (bleQueue and the
    /// engine are both serial), so an announce that binds a link is
    /// attributed before the directed frames that ride behind it — the
    /// same-batch spoof protection the old bleQueue-side attribution
    /// enforced with a batch-local binding.
    func ingestDecodedPacket(
        _ packet: BitchatPacket,
        link: BLEIngressLinkID,
        linkDescription: String
    ) {
        guard let lifecycleGeneration = capturePanicLifecycleGeneration() else { return }
        messageQueue.async { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(lifecycleGeneration) else {
                return
            }
            self.attributeAndHandlePacket(packet, link: link, linkDescription: linkDescription)
        }
    }

    /// Engine-confined attribution: resolves the link's bound owner,
    /// admits or rejects the claimed sender, lets a duplicate copy of an
    /// already verified direct announce bind an unbound link (the first
    /// copy binds in `handleAnnounce` after verification —
    /// `rebindLinkAfterVerifiedDirectAnnounce`), records ingress, and
    /// hands the packet to the handler pipeline.
    func attributeAndHandlePacket(
        _ packet: BitchatPacket,
        link: BLEIngressLinkID,
        linkDescription: String
    ) {
        let claimedSenderID = PeerID(hexData: packet.senderID)
        let linkBoundPeerID = linkBindings.boundPeer(for: link)
        let context = acceptedIngressContext(
            for: packet,
            claimedSenderID: claimedSenderID,
            boundPeerID: linkBoundPeerID,
            linkDescription: linkDescription
        )
        guard let context else { return }

        if packet.type != MessageType.announce.rawValue {
            SecureLogger.debug("📦 Decoded packet type: \(packet.type) from sender: \(claimedSenderID.id.prefix(8))… (\(linkDescription))", category: .ble)
        }

        let messageID = BLEIngressLinkRegistry.messageID(for: packet)
        // A direct copy of the exact Noise handshake packet that just
        // established `claimedSenderID`'s current session may arrive on
        // their bound link right after a faster relayed copy already
        // completed the handshake (either within `bleIngressRecordLifetimeSeconds`
        // or after the short ingress record expires while `messageDeduplicator`
        // still deduplicates the packet). Promote that direct link so a
        // follow-up announce does not tear down the fresh session.
        if packet.type == MessageType.noiseHandshake.rawValue,
           packet.ttl == messageTTL,
           linkBindings.boundPeer(for: link) == claimedSenderID,
           noiseService.hasEstablishedSession(with: claimedSenderID),
           authenticatedHandshakePacketOwners.value(for: claimedSenderID.toShort(), now: Date()) == messageID {
            linkAuth.markAuthenticated(link, owner: claimedSenderID)
        }
        let priorIngressPeers = ingressLinks.allPeerIDs(forMessageID: messageID)
        guard recordIngressIfNew(messageID: messageID, link: link, peerID: context.receivedFromPeerID) else {
            // A duplicate copy of an already signature-verified direct announce
            // arriving on a second unbound link (e.g. dual links to one phone)
            // may bind that unbound link safely; unverified announces never
            // enter `verifiedDirectAnnounceOwners` and never bind any link.
            if packet.type == MessageType.announce.rawValue,
               packet.ttl == messageTTL,
               linkBindings.boundPeer(for: link) == nil,
               verifiedDirectAnnounceOwners.value(for: messageID, now: Date()) == claimedSenderID {
                bindUnboundLinkAfterVerifiedDirectAnnounce(link, to: claimedSenderID)
            }
            // Broadcast duplicate suppression: if a distinct neighbor already
            // relayed this broadcast while our own relay is waiting in its
            // jitter window, cancel our scheduled relay in dense graphs.
            // Fragments, directed packets, and live types that gossip sync
            // never stores (voice frames, gateway/bridge carriers) are
            // excluded: a leaf behind this node has no other way to get them.
            if packet.type != MessageType.fragment.rawValue,
               packet.type != MessageType.voiceFrame.rawValue,
               packet.type != MessageType.nostrCarrier.rawValue,
               BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID),
               !priorIngressPeers.contains(context.receivedFromPeerID),
               BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: peerRegistry.connectedCount) {
                scheduledRelays.cancel(messageID: messageID)
            }
            return
        }

        handleReceivedPacket(
            packet,
            from: context.receivedFromPeerID,
            precomputedMessageID: messageID,
            boundPeerID: linkBoundPeerID,
            ingressLink: link
        )
    }

    func handleReceivedPacket(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        precomputedMessageID: String? = nil,
        boundPeerID: PeerID? = nil,
        ingressLink: BLEIngressLinkID? = nil,
        isReassembledFromFragments: Bool = false
    ) {
        let isNoisePacket = packet.type == MessageType.noiseHandshake.rawValue
            || packet.type == MessageType.noiseEncrypted.rawValue
        let inheritedIngressLink = ingressLink
            ?? (DispatchQueue.getSpecific(key: messageQueueKey) != nil ? activePacketIngressLink : nil)

        // Capture the panic lifecycle at the first off-messageQueue handoff.
        if DispatchQueue.getSpecific(key: messageQueueKey) == nil {
            guard let lifecycleGeneration =
                    capturePanicLifecycleGeneration() else {
                return
            }
            #if DEBUG
            _test_beforeReceivePacketHandoff?()
            #endif
            messageQueue.async { [weak self] in
                guard let self,
                      self.isCurrentPanicLifecycleGeneration(
                          lifecycleGeneration
                      ) else {
                    return
                }
                #if DEBUG
                self._test_onReceivePacketHandoff?()
                #endif
                self.handleReceivedPacketOnQueue(
                    packet,
                    from: peerID,
                    precomputedMessageID: precomputedMessageID,
                    boundPeerID: boundPeerID,
                    ingressLink: inheritedIngressLink,
                    isReassembledFromFragments: isReassembledFromFragments
                )
            }
            return
        }

        if isNoisePacket {
            guard let lifecycleGeneration =
                    capturePanicLifecycleGeneration() else {
                return
            }
            messageQueue.async { [weak self] in
                guard let self,
                      self.isCurrentPanicLifecycleGeneration(
                          lifecycleGeneration
                      ) else {
                    return
                }
                self.handleReceivedPacketOnQueue(
                    packet,
                    from: peerID,
                    precomputedMessageID: precomputedMessageID,
                    boundPeerID: boundPeerID,
                    ingressLink: inheritedIngressLink,
                    isReassembledFromFragments: isReassembledFromFragments
                )
            }
        } else {
            handleReceivedPacketOnQueue(
                packet,
                from: peerID,
                precomputedMessageID: precomputedMessageID,
                boundPeerID: boundPeerID,
                ingressLink: inheritedIngressLink,
                isReassembledFromFragments: isReassembledFromFragments
            )
        }
    }

    func handleReceivedPacketOnQueue(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        precomputedMessageID: String? = nil,
        boundPeerID: PeerID? = nil,
        ingressLink: BLEIngressLinkID? = nil,
        isReassembledFromFragments: Bool = false
    ) {
        let context = BLEReceivePipeline.context(
            for: packet,
            localPeerID: myPeerID,
            precomputedMessageID: precomputedMessageID
        )
        let senderID = context.senderID
        let messageID = context.messageID
        let resolvedIngressLink = ingressLink
            ?? activePacketIngressLink
            ?? ingressLinks.record(forMessageID: messageID)?.link
        let previousIngressLink = activePacketIngressLink
        activePacketIngressLink = resolvedIngressLink
        defer { activePacketIngressLink = previousIngressLink }
        
        // Only log non-announce packets to reduce noise
        if context.logsHandlingDetails {
            // Log packet details for debugging
            SecureLogger.debug(
                "📦 Rx pkt=\(Self.packetLogKey(messageID)) type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) ttl=\(packet.ttl) via=\(peerID.id.prefix(8))…",
                category: .ble
            )
        }
        
        if dropDuplicatePacketIfNeeded(
            context: context,
            messageID: messageID,
            isBroadcast: BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
        ) { return }
        
        // Update peer info without verbose logging - update the peer we received from, not the original sender
        updatePeerLastSeen(peerID)

        // Already executing on the serial engine queue; record traffic and route health inline.
        recentTrafficTracker.recordPacket(at: Date())
        sourceRouteFailures.noteInboundActivity(from: senderID)

        #if os(iOS)
        // The maintenance timer is suspended with the app, so a packet arriving
        // while backgrounded means the radio woke us — use the wake window to
        // run the announce/flush/drain pass the timer would have run.
        if !isAppActive {
            bleQueue.async { [weak self] in self?.performBackgroundWakeMaintenanceIfStale() }
        }
        #endif

        var senderVersionAuthenticated = false

        // Process by type
        switch context.messageType {
        case .announce:
            guard handleAnnounce(packet, from: senderID) else { return }
            senderVersionAuthenticated = true

        case .announceV2:
            // Parsed and ignored on purpose. The wire format and derivations are
            // implemented and tested (see PeerIDRotation, AnnounceV2Packet), but
            // consuming presence from it needs the replacement identity binding
            // and the peer-list policy for unverified presence, both of which are
            // still open questions in docs/PEER-ID-ROTATION.md. Accepting it now
            // would add unauthenticated entries to the peer list, and falling
            // through would blindly relay unvalidated payloads across the mesh.
            return

        case .message:
            guard handleMessage(packet, from: senderID) else { return }
            senderVersionAuthenticated = true
            
        case .requestSync:
            senderVersionAuthenticated = handleRequestSync(packet, from: senderID)
            
        case .noiseHandshake:
            // Noise does not authenticate the outer packet.version header, so
            // only trust v2 on a direct, unfragmented Noise-authenticated link.
            if handleNoiseHandshake(packet, from: senderID),
               !isReassembledFromFragments,
               peerID == senderID {
                senderVersionAuthenticated = isNoiseAuthenticatedIngressLink(resolvedIngressLink, for: senderID)
            }
            
        case .noiseEncrypted:
            if handleNoiseEncrypted(packet, from: senderID),
               !isReassembledFromFragments,
               peerID == senderID {
                senderVersionAuthenticated = isNoiseAuthenticatedIngressLink(resolvedIngressLink, for: senderID)
            }
            
        case .fragment:
            guard handleFragment(packet, from: senderID, boundPeerID: boundPeerID) else { return }
            
        case .fileTransfer:
            // Broadcast files that fail sender authentication must not spread
            // to downstream (possibly older, ungated) nodes; skip the relay
            // step below, like invalid board posts and voice frames.
            guard handleFileTransfer(packet, from: senderID) else { return }
            senderVersionAuthenticated = true

        case .courierEnvelope:
            handleCourierEnvelope(packet, from: peerID)

        case .groupMessage:
            guard handleGroupMessage(packet, from: senderID) else { return }

        case .prekeyBundle:
            guard handlePrekeyBundle(packet, from: senderID) else { return }
            senderVersionAuthenticated = true

        case .boardPost:
            // Invalid or deleted posts must not spread; skip the relay step.
            guard handleBoardPost(packet, from: senderID) else { return }
        case .nostrCarrier:
            // Rejected broadcast carriers must not spread, like voice frames.
            guard handleNostrCarrier(packet, from: peerID) else { return }

        case .voiceFrame:
            // Rejected frames (unsigned/stale/spoofed) must not spread; skip
            // the relay step below, like invalid board posts.
            guard handleVoiceFrame(packet, from: senderID) else { return }
            senderVersionAuthenticated = true

        case .ping:
            // Rate limiting must key on the physical ingress link (`BLEIngressLinkID`),
            // not a claimed or link-derived `PeerID`: on an unbound link, `peerID`
            // falls back to `outer.senderID`, which an unannounced neighbor could
            // otherwise rotate freely across single-frame or fragmented pings.
            handleMeshPing(packet, ingressLink: resolvedIngressLink)

        case .pong:
            handleMeshPong(packet, from: senderID)

        case .leave:
            // A forged leave must neither evict the claimed peer nor spread
            // to downstream nodes.
            guard handleLeave(packet, from: senderID) else { return }

        case .none:
            // Drop unrecognized wire types instead of blindly relaying up to
            // the default 128 KiB payload limit with no authentication.
            SecureLogger.warning("⚠️ Dropping unknown message type: \(packet.type)", category: .ble)
            return
        }

        // Per-peer protocol version: originated source routes only use hops
        // observed speaking v2 (a v1-only node cannot decode v2 frames).
        // Record only after sender/link authentication so unauthenticated or
        // spoofed packets cannot promote a v1-only peer to v2.
        if packet.version >= 2 {
            if senderVersionAuthenticated {
                meshTopology.recordObservedVersion(packet.version, for: packet.senderID)
            }
            if !isReassembledFromFragments,
               peerID != senderID,
               isNoiseAuthenticatedIngressLink(resolvedIngressLink, for: peerID) {
                meshTopology.recordObservedVersion(packet.version, for: routingData(for: peerID))
            }
        }
        
        if forwardAlongRouteIfNeeded(packet) {
            return
        }
        
        scheduleRelayIfNeeded(packet, senderID: senderID, messageID: messageID)
    }

    private func isNoiseAuthenticatedIngressLink(
        _ link: BLEIngressLinkID?,
        for peerID: PeerID
    ) -> Bool {
        guard let link else { return false }
        return linkAuth.isAuthenticated(link, for: peerID)
            && linkBindings.boundPeer(for: link) == peerID
    }

    func dropDuplicatePacketIfNeeded(
        context: BLEReceivedPacketContext,
        messageID: String,
        isBroadcast: Bool
    ) -> Bool {
        guard context.shouldDeduplicate, messageDeduplicator.isDuplicate(messageID) else {
            return false
        }

        if context.logsHandlingDetails {
            SecureLogger.debug("⚠️ Duplicate packet ignored pkt=\(Self.packetLogKey(messageID))", category: .ble)
        }

        let connectedCount = peerRegistry.connectedCount
        if isBroadcast,
           BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: connectedCount) {
            if scheduledRelays.cancel(messageID: messageID), context.logsHandlingDetails {
                SecureLogger.debug(
                    "🔁 Relay cancelled (dup suppress) pkt=\(Self.packetLogKey(messageID)) deg=\(connectedCount)",
                    category: .ble
                )
            }
        }

        return true
    }

    func scheduleRelayIfNeeded(_ packet: BitchatPacket, senderID: PeerID, messageID: String) {
        let degree = peerRegistry.connectedCount
        let decision = BLEReceivePipeline.relayDecision(
            for: packet,
            senderID: senderID,
            localPeerID: myPeerID,
            degree: degree,
            highDegreeThreshold: highDegreeThreshold
        )
        let isAnnounce = packet.type == MessageType.announce.rawValue
        guard decision.shouldRelay else {
            if !isAnnounce,
               senderID != myPeerID,
               !( !BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
                    && PeerID(hexData: packet.recipientID) == myPeerID ) {
                SecureLogger.debug(
                    "🔁 Relay drop pkt=\(Self.packetLogKey(messageID)) type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) ttl=\(packet.ttl) deg=\(degree)",
                    category: .ble
                )
            }
            return
        }

        let priority = BLEReceivePipeline.relayPriority(for: packet)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            _ = self.onEngine {
                self.scheduledRelays.remove(messageID: messageID)
            }
            var relayPacket = packet
            relayPacket.ttl = decision.newTTL
            self.broadcastPacket(relayPacket, precomputedMessageID: messageID)
        }

        guard scheduledRelays.schedule(work, messageID: messageID, priority: priority) else {
            if !isAnnounce {
                SecureLogger.debug(
                    "🔁 Relay shed (queue full) pkt=\(Self.packetLogKey(messageID)) type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID))",
                    category: .ble
                )
            }
            return
        }

        if !isAnnounce {
            SecureLogger.debug(
                "🔁 Relay scheduled pkt=\(Self.packetLogKey(messageID)) type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) ttl=\(packet.ttl)->\(decision.newTTL) delay=\(decision.delayMs)ms deg=\(degree)",
                category: .ble
            )
        }

        engineScheduler.schedule(after: Double(decision.delayMs) / 1_000, execute: work)
    }

    /// The message ID without its leading sender ID ("<timestamp>-<type>-<digest>"),
    /// so `pkt=` tells packets apart while `src=` names the sender.
    static func packetLogKey(_ messageID: String) -> Substring {
        guard let dash = messageID.firstIndex(of: "-") else { return Substring(messageID) }
        return messageID[messageID.index(after: dash)...]
    }

    static func packetTypeLabel(_ rawType: UInt8) -> String {
        let name = MessageType(rawValue: rawType)?.description ?? "unknown"
        return "\(name)(0x\(String(format: "%02x", rawType)))"
    }

    static func recipientLabel(_ recipientID: Data?) -> String {
        guard let recipientID,
              !BLEPacketFreshnessPolicy.isBroadcastRecipient(recipientID) else {
            return "bcast"
        }
        let peer = PeerID(hexData: recipientID)
        return "\(peer.id.prefix(8))…"
    }

    func logStartupIdentityBanner() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let fp = noiseService.getIdentityFingerprint()
        SecureLogger.info(
            "🚀 Session start peer=\(myPeerID.id.prefix(8))… fp=\(fp.prefix(8))… app=\(version)(\(build)) logLevel=\(SecureLogger.minimumLevel.rawValue)",
            category: .ble
        )
    }
    
    // MARK: Helper Functions
    
    func sendPendingNoisePayloadsAfterHandshake(for peerID: PeerID) {
        let peerID = peerID.toShort()
        let payloads = onEngine { () -> [BLEPendingTypedPayload] in
            let pending = pendingNoiseSessionQueues.takeTypedPayloads(for: peerID)
            // Handle route payloads before leaving the engine. A Stealth purge
            // cannot then miss a binding held in an in-flight drain's local list.
            return pending.filter { item in
                guard item.payload.first == NoisePayloadType.nostrRouteExchange.rawValue else { return true }
                guard canSendTypedNoisePayload(item.payload) else { return false }
                do {
                    let packet = try makeEncryptedNoisePacket(item.payload, to: peerID)
                    guard canSendTypedNoisePayload(item.payload) else { return false }
                    broadcastPacket(packet)
                } catch {
                    SecureLogger.error("Failed to send queued Nostr route exchange: \(error)")
                }
                return false
            }
        }
        guard !payloads.isEmpty else { return }
        SecureLogger.debug("📤 Sending \(payloads.count) pending noise payloads to \(peerID.id.prefix(8))… after handshake", category: .ble)
        for pending in payloads {
            let isPrivateMedia = NoisePayloadType.isPrivateFile(rawValue: pending.payload.first)
            let isTriBandControl = NoisePayloadType.isTriBandControl(rawValue: pending.payload.first)
            let privateMediaTransferId = isPrivateMedia ? pending.transferId : nil

            if isTriBandControl, isMeshPeerBlocked(peerID) {
                continue
            }

            if isPrivateMedia {
                switch privateMediaSendPolicy(to: peerID) {
                case .encrypted:
                    break

                case .awaitingCapabilityProof:
                    // Handshake completion alone is insufficient. Put the
                    // exact payload back until authenticated 0x21 state
                    // arrives; that handler calls this drain again.
                    onEngine {
                        enqueuePendingTypedPayload(
                            pending.payload,
                            transferId: pending.transferId,
                            for: peerID
                        )
                    }
                    continue

                case .legacyRequiresConsent, .blockedDowngrade:
                    if let transferId = pending.transferId {
                        TransferProgressManager.shared.rejectBeforeStart(
                            id: transferId,
                            reason: String(
                                localized: "content.delivery.reason.private_media_capability_unresolved",
                                defaultValue: "Could not confirm encrypted media support",
                                comment: "Failure reason when queued private media cannot be authenticated after handshake"
                            )
                        )
                        privateMediaTransferAdmissions.finish(transferId)
                    }
                    continue
                }
            }
            if let transferId = privateMediaTransferId,
               !privateMediaTransferAdmissions.isActive(transferId) {
                privateMediaTransferAdmissions.finish(transferId)
                continue
            }
            do {
                let packet = try makeEncryptedNoisePacket(pending.payload, to: peerID)
                if let transferId = privateMediaTransferId,
                   !privateMediaTransferAdmissions.isActive(transferId) {
                    privateMediaTransferAdmissions.finish(transferId)
                    continue
                }
                broadcastPacket(
                    packet,
                    transferId: pending.transferId,
                    requiresPrivateMediaAdmission: privateMediaTransferId != nil
                )
            } catch {
                SecureLogger.error("❌ Failed to send pending noise payload to \(peerID.id.prefix(8))…: \(error)")
                if let transferId = pending.transferId {
                    TransferProgressManager.shared.rejectBeforeStart(
                        id: transferId,
                        reason: String(
                            localized: "content.delivery.reason.encryption_failed",
                            defaultValue: "Failed to encrypt media",
                            comment: "Failure reason shown when queued private media cannot be encrypted after handshake"
                        )
                    )
                    privateMediaTransferAdmissions.finish(transferId)
                }
            }
        }
    }
    
    func updatePeerLastSeen(_ peerID: PeerID) {
        peerRegistry.mutate { $0.updateLastSeen(peerID, at: Date()) }
    }

    // Debounced disconnect notifier to avoid duplicate disconnect callbacks within a short window
    @MainActor
    func notifyPeerDisconnectedDebounced(_ peerID: PeerID) {
        if disconnectNotifyDebouncer.shouldEmit(
            peerID: peerID,
            now: Date(),
            minimumInterval: TransportConfig.bleDisconnectNotifyDebounceSeconds
        ) {
            deliverTransportEvent(.peerDisconnected(peerID))
        }
    }
    
    // NEW: Publish peer snapshots to subscribers and notify Transport delegates
    func publishFullPeerData(includePeerListEvent: Bool = false) {
        let transportPeers = peerRegistry.transportSnapshots(selfNickname: myNickname)
        let currentPeerIDs = includePeerListEvent ? peerRegistry.peerIDs : nil
        notifyUI { [weak self] in
            guard let self else { return }
            self.peerEventsDelegate?.didUpdatePeerSnapshots(transportPeers)
            if let currentPeerIDs {
                self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
            }
        }
    }
    
}
