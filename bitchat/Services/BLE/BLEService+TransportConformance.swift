//
// BLEService+TransportConformance.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation
import CoreBluetooth
import Combine
#if os(iOS)
import UIKit
#endif

extension BLEService {
    func currentPeerSnapshots() -> [TransportPeerSnapshot] {
        peerRegistry.transportSnapshots(selfNickname: myNickname)
    }
    
    // MARK: Identity

    /// Derived from the Noise identity fingerprint. Reads can originate from
    /// the main actor, message queue, Bluetooth queue, and maintenance timer,
    /// so all three local identity fields live in one lock-backed snapshot.
    var myPeerID: PeerID { localIdentityState.snapshot().peerID }
    var myNickname: String { localIdentityState.snapshot().nickname }
    var myPeerIDData: Data { localIdentityState.snapshot().peerIDData }

    /// Sole mutator for `myNickname`: updates the stored value and force-sends
    /// an announce so peers learn the new name.
    func setNickname(_ nickname: String) {
        localIdentityState.setNickname(nickname)
        // Send announce to notify peers of nickname change (force send)
        sendAnnounce(forceSend: true)
    }
    
    // MARK: Lifecycle
    
    /// Creates and starts the periodic maintenance timer if it is not already
    /// running. Serialized onto `bleQueue` so `maintenanceTimer` and
    /// `maintenanceIntervalSeconds` stay strictly bleQueue-confined across
    /// start, cadence updates, and shutdown.
    func startMaintenanceTimer() {
        let start = { [weak self] in
            guard let self,
                  !self.isPanicSuspended,
                  self.meshBackgroundEnabled,
                  self.maintenanceTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.bleQueue)
            self.maintenanceIntervalSeconds = TransportConfig.bleMaintenanceInterval
            timer.schedule(deadline: .now() + TransportConfig.bleMaintenanceInterval,
                           repeating: TransportConfig.bleMaintenanceInterval,
                           leeway: .seconds(TransportConfig.bleMaintenanceLeewaySeconds))
            timer.setEventHandler { [weak self] in
                self?.performMaintenance()
            }
            timer.resume()
            self.maintenanceTimer = timer
        }
        if isOnBLEQueue {
            start()
        } else {
            bleQueue.sync(execute: start)
        }
    }

    /// Stretches the maintenance timer when completely idle (no active links,
    /// no known peers, no queued candidates, no pending buffers) and snaps
    /// back to the standard active cadence as soon as peers, candidates, or
    /// traffic return so fragment stall recovery and retries stay unchanged.
    /// Must run on `bleQueue`.
    func updateMaintenanceCadence(isIdle: Bool) {
        guard let timer = maintenanceTimer else { return }
        let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let targetInterval: TimeInterval
        let targetLeeway: DispatchTimeInterval
        if isIdle {
            targetInterval = isLowPower ? 20.0 : 15.0
            targetLeeway = .seconds(3)
        } else {
            targetInterval = TransportConfig.bleMaintenanceInterval
            targetLeeway = .seconds(TransportConfig.bleMaintenanceLeewaySeconds)
        }
        guard targetInterval != maintenanceIntervalSeconds else { return }
        maintenanceIntervalSeconds = targetInterval
        timer.schedule(deadline: .now() + targetInterval, repeating: targetInterval, leeway: targetLeeway)
    }

    /// Shared idle predicate (bleQueue-confined): true only when no physical links,
    /// known peers, queued candidates, or pending outbound buffers remain.
    func isCompletelyIdle(hasActiveLinks: Bool, hasNoPeers: Bool) -> Bool {
        !hasActiveLinks
            && hasNoPeers
            && radio.candidateCount == 0
            && pendingNotifications.isEmpty
            && pendingPeripheralWrites.isEmpty
    }

    /// Snaps maintenance cadence back to active when a link comes online on `bleQueue`.
    func wakeMaintenanceCadenceIfNeeded() {
        updateMaintenanceCadence(isIdle: false)
    }

    @objc func powerStateDidChange() {
        bleQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            let (connectedCount, hasNoPeers) = self.peerRegistry.read { ($0.connectedCount, $0.isEmpty) }
            self.radio.updateScanningDutyCycle(connectedCount: connectedCount)
            let isIdle = self.isCompletelyIdle(
                hasActiveLinks: self.linkStateStore.hasActiveLinks,
                hasNoPeers: hasNoPeers
            )
            self.updateMaintenanceCadence(isIdle: isIdle)
        }
    }

    func startServices() {
        guard let lifecycleGeneration =
                capturePanicLifecycleGeneration() else { return }
        logStartupIdentityBanner()
        initializeBluetoothManagersIfNeeded()
        if gossipSyncManager == nil {
            restartGossipManager()
        }
        // Restart the maintenance timer if a prior stopServices() cancelled it
        // (e.g. the panic flow), otherwise periodic announces, peer reconciliation
        // and cache cleanup would never resume until app restart.
        startMaintenanceTimer()

        // Start BLE services on bleQueue to preserve CoreBluetooth queue affinity
        // and route scanning through radio so scan options and pauses stay consistent.
        bleQueue.async { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(lifecycleGeneration) else { return }
            self.radio.startScanning()
            // Restart peripheral advertising if Bluetooth is already powered on
            // (e.g. after stopServicesImmediatelyForPanic() stopped advertising
            // without tearing down the CBPeripheralManager).
            self.ensurePeripheralAdvertisingIfPoweredOn()
        }
        
        // Send initial announce after services are ready
        // Use longer delay to avoid conflicts with other announces
        engineScheduler.schedule(after: TransportConfig.bleInitialAnnounceDelaySeconds) { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(
                    lifecycleGeneration
                  ) else { return }
            self.sendAnnounce(forceSend: true)
        }
    }
    
    func stopServices() {
        let localIdentity = localIdentityState.snapshot()
        // Send leave message synchronously to ensure delivery
        var leavePacket = BitchatPacket(
            type: MessageType.leave.rawValue,
            senderID: localIdentity.peerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data(),
            signature: nil,
            ttl: messageTTL
        )

        if let signed = noiseService.signPacket(leavePacket) {
            leavePacket = signed
        }

        // Send immediately to all connected peers (synchronized access to BLE state)
        if let data = leavePacket.toBinaryData(padding: false) {
            let leavePriority = BLEOutboundPacketPolicy.priority(for: leavePacket, data: data)

            // Snapshot BLE state under bleQueue to avoid races with delegate callbacks
            let (peripheralStates, centralsCount, char) = bleQueue.sync {
                (linkStateStore.peripheralStates, linkStateStore.subscribedCentralCount, characteristic)
            }

            // Send to peripherals we're connected to as central
            for state in peripheralStates where state.isConnected {
                if let characteristic = state.characteristic {
                    writeOrEnqueue(data, to: state.peripheral, characteristic: characteristic, priority: leavePriority)
                }
            }

            // Send to centrals subscribed to us as peripheral (on bleQueue to
            // stay affine with CBPeripheralManager delegate callbacks).
            if centralsCount > 0, let ch = char {
                bleQueue.sync {
                    _ = self.peripheralManager?.updateValue(data, for: ch, onSubscribedCentrals: nil)
                }
            }
        }

        // Give leave message a moment to send (cooperative delay allows BLE callbacks to fire)
        let deadline = Date().addingTimeInterval(TransportConfig.bleThreadSleepWriteShortDelaySeconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        shutdownRadioAndDisconnectPeripherals()
    }

    /// Panic cannot spend its security boundary sending a signed LEAVE or
    /// pumping the main run loop. Close the radio and timers immediately;
    /// the identity/session cleanup follows synchronously.
    func stopServicesImmediatelyForPanic() {
        shutdownRadioAndDisconnectPeripherals()
    }

    func shutdownRadioAndDisconnectPeripherals() {
        backgroundWakeCoordinator.endWakeWindow()
        // Clear pending notifications, stop timers/duty-cycle, and tear down
        // CoreBluetooth radio activity on bleQueue so shutdown cannot race
        // delegate callbacks or in-flight scan-resume work.
        bleQueue.sync {
            postSubscribeAnnouncePendingPeripherals.removeAll()
            pendingNotifications.removeAll()
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            radio.stopDutyCycle()
            radio.cancelFragmentScanPauses()
            if let central = centralManager, central.state == .poweredOn {
                if central.isScanning {
                    central.stopScan()
                }
                for state in linkStateStore.peripheralStates {
                    _ = radio.cancelPeripheralConnection(state.peripheral, using: central, expected: true)
                }
            }
            if let peripheral = peripheralManager, peripheral.state == .poweredOn, peripheral.isAdvertising {
                peripheral.stopAdvertising()
            }
        }
    }

    // MARK: - Background Lifecycle & State Restoration (MeshBackgroundLifecycleControlling)

    var lastAllPeersDisconnectedAt: Date? {
        peerRegistry.lastAllPeersDisconnectedAt
    }

    var lastCompletedEmptyInterval: MeshEmptyInterval? {
        peerRegistry.lastCompletedEmptyInterval
    }

    #if os(iOS)
    /// Prepares for OS background termination on iOS WITHOUT cancelling
    /// CoreBluetooth scans, advertising, or pending connections so iOS
    /// preserves state restoration and relaunches the app when peers appear.
    func prepareForSystemTerminationPreservingRestoration() {
        gossipSyncManager?.persistNow()
        backgroundWakeCoordinator.endWakeWindow()
        bleQueue.sync {
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            radio.stopDutyCycle()
            radio.cancelFragmentScanPauses()
            if !isPanicSuspended {
                radio.startScanning()
                ensurePeripheralAdvertisingIfPoweredOn()
            }
        }
    }

    func noteBackgroundRestorationLaunch(
        centralIdentifiers: [String],
        peripheralIdentifiers: [String]
    ) {
        SecureLogger.info(
            "♻️ Background launch restoration: centrals=\(centralIdentifiers) peripherals=\(peripheralIdentifiers)",
            category: .ble
        )
        guard !isPanicSuspended else { return }
        initializeBluetoothManagersIfNeeded()
        extendBackgroundWakeIfNeeded(reason: "launch-restore")
    }
    #endif

    func performBackgroundMeshHealthRefresh() {
        guard !isPanicSuspended else { return }
        initializeBluetoothManagersIfNeeded()
        extendBackgroundWakeIfNeeded(reason: "bg-refresh")
        bleQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            self.radio.cancelFragmentScanPauses()
            self.radio.stopDutyCycle()
            self.radio.pruneExpiredPendingConnects()
            if let central = self.centralManager, central.state == .poweredOn {
                self.radio.reconcileRestoredPendingConnects()
                self.adoptOSConnectedPeripherals(using: central)
                // Synchronously restart scanning to clear CoreBluetooth's
                // background duplicate-suppression filter (`AllowDuplicates: false`)
                // so stationary nearby peers are rediscovered.
                self.radio.restartScanning()
                #if os(iOS)
                if !self.isAppActive {
                    self.radio.armPendingBackgroundConnects(runSynchronouslyIfOnQueue: true)
                }
                #endif
            }
            self.ensurePeripheralAdvertisingIfPoweredOn()
            self.radio.tryConnectFromQueue()
            self.checkPeerConnectivity()
            self.drainPendingNotificationsIfPossible()
            self.drainAllPendingWrites()
        }
    }
    
    func emergencyDisconnectAll() {
        stopServices()
        clearEmergencySessionState()
    }

    func clearEmergencySessionState() {
        // Clear all sessions and peers
        let cancelled = onEngine {
            let entries = outboundFragmentTransfers.removeAll().map {
                (id: $0.id, items: $0.workItems)
            }
            let pingTimeouts = meshPings.reset()
            peerRegistry.mutate { $0.removeAll() }
            fragmentAssemblyBuffer.removeAll()
            sourceRouteFailures = BLESourceRouteFailureCache()
            // Also clear pending message queues to avoid stale state across sessions
            pendingNoiseSessionQueues.removeAll()
            pendingDirectedRelays.removeAll()
            // Identity domain is engine-owned: bindings and link proofs
            // clear here, physical link state clears on bleQueue below.
            linkBindings.removeAll()
            linkAuth.removeAll()
            return (transfers: entries, pingTimeouts: pingTimeouts)
        }

        for entry in cancelled.transfers {
            entry.items.forEach { $0.cancel() }
            TransferProgressManager.shared.cancel(id: entry.id)
        }
        cancelled.pingTimeouts.forEach { $0.cancel() }

        // Clear processed messages
        messageDeduplicator.reset()

        // Clear peripheral references (synchronized access to avoid races with BLE callbacks)
        bleQueue.sync {
            linkStateStore.clearAll()
            radio.reset()
            subscriptionAnnounceLimiter.removeAll()
        }
        meshTopology.reset()
    }
    
    // MARK: Connectivity and peers
    
    func isPeerConnected(_ peerID: PeerID) -> Bool {
        // Accept both 16-hex short IDs and 64-hex Noise keys
        return peerRegistry.isConnected(peerID)
    }

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        // Accept both 16-hex short IDs and 64-hex Noise keys
        peerRegistry.isReachable(peerID, now: Date())
    }

    func canDeliverSecurely(to peerID: PeerID) -> Bool {
        // A live link binding alone is forgeable: the rotation heal rebinds a
        // link on a signature-verified "direct" announce, but directness rides
        // on the unsigned TTL, so a replayed announce can bind an absent
        // peer's ID to the replayer's link. An established Noise session
        // proves the other end of the link holds the peer's private key.
        //
        // Sessions are keyed by the short wire ID, so normalize like
        // isPeerConnected does — a send keyed by the full 64-hex Noise key
        // must not misread an established session as insecure.
        noiseService.hasEstablishedSession(with: peerID.toShort())
    }

    func peerNickname(peerID: PeerID) -> String? {
        peerRegistry.nickname(for: peerID, connectedOnly: true)
    }

    /// Capabilities the peer advertised in its last verified announce.
    /// Empty for peers that predate the capabilities TLV.
    func peerCapabilities(_ peerID: PeerID) -> PeerCapabilities {
        peerRegistry.capabilities(for: peerID)
    }

    func authenticatedPrivateMediaReceiptSessionGeneration(
        to peerID: PeerID
    ) -> UUID? {
        let normalizedPeerID = peerID.toShort()
        let currentNoiseGeneration =
            noiseService.sessionGeneration(for: normalizedPeerID)
        return privateMediaSessions.receiptSessionGeneration(
            for: normalizedPeerID,
            currentNoiseGeneration: currentNoiseGeneration
        )
    }

    func privateMediaPolicyFingerprint(
        for peerID: PeerID,
        expectedSessionGeneration: UUID?
    ) -> String? {
        let normalizedPeerID = peerID.toShort()
        if let expectedSessionGeneration,
           noiseService.sessionGeneration(for: normalizedPeerID)
                == expectedSessionGeneration,
           let fingerprint = noiseService.getPeerFingerprint(normalizedPeerID),
           noiseService.sessionGeneration(for: normalizedPeerID)
                == expectedSessionGeneration {
            // The exact authenticated Noise static key is stronger than a
            // registry entry populated by a public announce.
            return fingerprint
        }
        return peerRegistry.info(for: normalizedPeerID)?
            .noisePublicKey?
            .sha256Fingerprint()
    }

    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy {
        let normalizedPeerID = peerID.toShort()
        let state: (
            capabilities: PeerCapabilities,
            fingerprint: String?,
            sessionGeneration: UUID?,
            authenticatedState: BLEAuthenticatedPeerStateObservation?,
            timedOut: BLEPrivateMediaProofTimeoutMarker?
        ) = {
            let info = peerRegistry.info(for: normalizedPeerID)
            let session = privateMediaSessions.policyInputs(for: normalizedPeerID)
            return (
                info?.capabilities ?? [],
                info?.noisePublicKey?.sha256Fingerprint(),
                session.sessionGeneration,
                session.authenticatedState,
                session.timedOut
            )
        }()
        let currentNoiseGeneration = noiseService.sessionGeneration(for: normalizedPeerID)

        // A session replacement can happen before its authentication callback
        // reaches messageQueue. Never reuse an observation from the previous
        // transport generation during that window.
        if state.sessionGeneration != currentNoiseGeneration {
            return .awaitingCapabilityProof
        }

        guard let fingerprint = privateMediaPolicyFingerprint(
            for: normalizedPeerID,
            expectedSessionGeneration: state.sessionGeneration
        ) ?? state.fingerprint else {
            // A raw fallback must be bound to the stable Noise key from a
            // verified registry entry; a routing ID alone can rotate or be
            // spoofed. Without that key neither proof nor safe migration state
            // can be attributed.
            return .blockedDowngrade
        }

        let wasPreviouslyCapable = identityManager.hasObservedPrivateMediaCapability(
            fingerprint: fingerprint
        )

        if let authenticated = state.authenticatedState,
           authenticated.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
           authenticated.sessionGeneration == state.sessionGeneration {
            if authenticated.capabilities.contains(.privateMedia) {
                return .encrypted
            }
            return wasPreviouslyCapable ? .blockedDowngrade : .legacyRequiresConsent
        }

        if let timedOut = state.timedOut,
           timedOut.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
           timedOut.sessionGeneration == state.sessionGeneration {
            // An idle post-handshake watchdog expiry (before any media send) on
            // a previously capable peer with remaining probe budget should still
            // actively re-probe `0x21` over the live session rather than
            // condemning the entire session on a single dropped BLE packet.
            if wasPreviouslyCapable,
               !timedOut.hadActiveWaiter,
               state.sessionGeneration != nil,
               privateMediaSessions.canProbePeerState(for: normalizedPeerID) {
                return .awaitingCapabilityProof
            }
            return wasPreviouslyCapable ? .blockedDowngrade : .legacyRequiresConsent
        }

        // The announce bit is a discovery hint only. It can trigger a Noise
        // handshake, but it cannot select encrypted media or create a durable
        // pin because anyone can copy a public Noise key into a self-signed
        // announce. A prior pin also re-confirms on each replacement session
        // so an authenticated no-bit response becomes a visible downgrade.
        if state.capabilities.contains(.privateMedia) || wasPreviouslyCapable {
            return .awaitingCapabilityProof
        }

        // Old clients that never advertised the bit remain eligible only for
        // the explicit, invocation-scoped legacy consent path.
        return .legacyRequiresConsent
    }

    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    ) {
        let normalizedPeerID = peerID.toShort()
        messageQueue.async { [weak self] in
            guard let self else { return }
            let immediate = self.privateMediaSendPolicy(to: normalizedPeerID)
            guard immediate == .awaitingCapabilityProof else {
                self.completePrivateMediaPolicyResolution([completion], with: immediate)
                return
            }

            let generation = self.privateMediaSessions.currentGeneration(for: normalizedPeerID)
            let fingerprint = self.privateMediaPolicyFingerprint(
                for: normalizedPeerID,
                expectedSessionGeneration: generation
            )
            guard let fingerprint else {
                self.completePrivateMediaPolicyResolution([completion], with: .blockedDowngrade)
                return
            }

            let clearedPassiveTimeout = self.privateMediaSessions.clearPassiveTimeoutForProbe(
                for: normalizedPeerID,
                fingerprint: fingerprint,
                currentNoiseGeneration: self.noiseService.sessionGeneration(for: normalizedPeerID)
            )

            let requestID = UUID()
            let registration = self.privateMediaSessions.registerPolicyResolution(
                for: normalizedPeerID,
                fingerprint: fingerprint,
                requestID: requestID,
                completion: completion
            )

            guard registration.registered else {
                self.completePrivateMediaPolicyResolution([completion], with: .blockedDowngrade)
                return
            }
            if registration.shouldSchedule {
                self.schedulePrivateMediaProofTimeout(
                    for: normalizedPeerID,
                    fingerprint: fingerprint,
                    sessionGeneration: registration.generation,
                    nonce: registration.nonce
                )
            }

            if self.noiseService.hasEstablishedSession(with: normalizedPeerID) {
                let liveGeneration = self.privateMediaSessions.currentGeneration(for: normalizedPeerID)
                self.probeAuthenticatedPeerStateIfNeeded(
                    to: normalizedPeerID,
                    expectedGeneration: liveGeneration,
                    scheduleDeferredIfThrottled: true
                )
                if clearedPassiveTimeout, let liveGeneration {
                    self.scheduleAuthenticatedPeerStateProbeRetry(
                        for: normalizedPeerID,
                        generation: liveGeneration
                    )
                }
            } else {
                self.initiateNoiseHandshake(with: normalizedPeerID)
            }
        }
    }

    func completePrivateMediaPolicyResolution(
        _ completions: [@MainActor @Sendable (PrivateMediaSendPolicy) -> Void],
        with policy: PrivateMediaSendPolicy
    ) {
        guard !completions.isEmpty else { return }
        notifyUI {
            completions.forEach { $0(policy) }
        }
    }

    func schedulePrivateMediaProofTimeout(
        for peerID: PeerID,
        fingerprint: String,
        sessionGeneration: UUID?,
        nonce: UUID
    ) {
        engineScheduler.schedule(after: TransportConfig.privateMediaCapabilityProofTimeoutSeconds) { [weak self] in
            self?.handlePrivateMediaProofTimeout(
                for: peerID,
                fingerprint: fingerprint,
                sessionGeneration: sessionGeneration,
                nonce: nonce
            )
        }
    }

    func handlePrivateMediaProofTimeout(
        for peerID: PeerID,
        fingerprint: String,
        sessionGeneration: UUID?,
        nonce: UUID
    ) {
        let peerID = peerID.toShort()
        // If a pre-handshake proof timer fires right as the Noise handshake
        // finishes on `noiseQueue` (before `handleNoisePeerAuthenticated` has
        // reconciled the new generation), reconcile the live generation so
        // waiting sends re-bind to its proof deadline instead of resolving to
        // `.awaitingCapabilityProof` and failing immediately.
        if sessionGeneration == nil,
           privateMediaSessions.currentGeneration(for: peerID) == nil,
           let liveGeneration = noiseService.sessionGeneration(for: peerID),
           let liveFingerprint = noiseService.getPeerFingerprint(peerID) {
            if DispatchQueue.getSpecific(key: messageQueueKey) != nil {
                handleNoisePeerAuthenticated(
                    peerID: peerID,
                    fingerprint: liveFingerprint,
                    sessionGeneration: liveGeneration
                )
            } else {
                messageQueue.async { [weak self] in
                    self?.handleNoisePeerAuthenticated(
                        peerID: peerID,
                        fingerprint: liveFingerprint,
                        sessionGeneration: liveGeneration
                    )
                }
            }
            return
        }
        let expiration = privateMediaSessions.expireProofDeadline(
            for: peerID,
            fingerprint: fingerprint,
            sessionGeneration: sessionGeneration,
            nonce: nonce
        )
        guard expiration.expired else { return }
        let policy = privateMediaSendPolicy(to: peerID)
        // The drain encrypts under the current session and never re-queues.
        // With the handshake still in flight past this deadline, every
        // encryption would fail and each parked ack, receipt or payload would
        // be dropped; leave them for the handshake-completion drain instead.
        if !expiration.deferredOutbound,
           noiseService.hasEstablishedSession(with: peerID) {
            sendPendingNoisePayloadsAfterHandshake(for: peerID)
        }
        completePrivateMediaPolicyResolution(expiration.completions, with: policy)
    }

    /// Enables or disables a runtime-advertised capability bit (e.g. the
    /// internet-gateway toggle) and re-announces so peers learn promptly.
    /// Build-time bits stay in `PeerCapabilities.localSupported`.
    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {
        guard localIdentityState.setCapability(capability, enabled: enabled) else { return }
        sendAnnounce(forceSend: true)
    }

    /// Reachable peers currently advertising the `.gateway` capability.
    func reachableGatewayPeers() -> [PeerID] {
        peerRegistry.reachablePeers(advertising: .gateway, now: Date())
    }

    /// Reachable peers currently advertising the `.bridge` capability.
    func reachableBridgePeers() -> [PeerID] {
        peerRegistry.reachablePeers(advertising: .bridge, now: Date())
    }

    /// A rendezvous cell advertised by a reachable bridge-capable peer's announce.
    func advertisedBridgeGeohash() -> String? {
        peerRegistry.advertisedBridgeGeohash(now: Date())
    }

    /// The rendezvous cell this device advertises in its own announces while
    /// bridging with the gateway toggle on. Set from the main actor; the
    /// value rides the next (forced) announce.
    func setLocalBridgeGeohash(_ cell: String?) {
        guard localIdentityState.setBridgeGeohash(cell) else { return }
        sendAnnounce(forceSend: true)
    }

    /// The radio-copy tag of the authenticated radio packet behind received
    /// public message `messageID`, while it is still held.
    func radioCopyTag(forPublicMessageID messageID: String) -> String? {
        radioCopyTags.tag(forMessageID: messageID)
    }

    /// The radio-copy tag of a public message just handed to `sendMessage`.
    /// That packet is signed on the message queue, so the tag is read behind
    /// it and handed over on the main actor; nil when no packet was signed.
    func radioCopyTag(
        forSentPublicMessageID messageID: String,
        completion: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        messageQueue.async { [radioCopyTags] in
            let tag = radioCopyTags.tag(forMessageID: messageID)
            Task { @MainActor in completion(tag) }
        }
    }

    func getPeerNicknames() -> [PeerID: String] {
        peerRegistry.displayNicknames(selfNickname: myNickname)
    }
    
    // MARK: Protocol utilities
    
    func getFingerprint(for peerID: PeerID) -> String? {
        peerRegistry.fingerprint(for: peerID)
    }
    
    func getNoiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        let normalizedPeerID = peerID.toShort()
        if noiseService.hasEstablishedSession(with: normalizedPeerID) {
            return .established
        } else if noiseService.hasSession(with: normalizedPeerID) {
            return .handshaking
        } else {
            return .none
        }
    }
    
    func triggerHandshake(with peerID: PeerID) {
        let normalizedPeerID = peerID.toShort()
        // Callers are on the main actor; the handshake broadcast sync-waits
        // on bleQueue for link state, so hop off main first.
        messageQueue.async { [weak self] in
            self?.initiateNoiseHandshake(with: normalizedPeerID)
        }
    }
    
    // MARK: Noise identity/session access (narrow Transport wrappers)

    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? {
        noiseService.getPeerPublicKeyData(peerID.toShort())
    }

    func noiseIdentityFingerprint() -> String {
        noiseService.getIdentityFingerprint()
    }

    func noiseStaticPublicKeyData() -> Data {
        noiseService.getStaticPublicKeyData()
    }

    func noiseSigningPublicKeyData() -> Data {
        noiseService.getSigningPublicKeyData()
    }

    func noiseSignData(_ data: Data) -> Data? {
        noiseService.signData(data)
    }

    func noiseVerifySignature(_ signature: Data, for data: Data, publicKey: Data) -> Bool {
        noiseService.verifySignature(signature, for: data, publicKey: publicKey)
    }

    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {
        // Persist externally installed callbacks so `resetIdentityForPanic()`
        // re-attaches them when it creates a fresh `NoiseEncryptionService`.
        externalNoiseCallbacksLock.lock()
        externalPeerAuthenticatedHandlers.append(onPeerAuthenticated)
        externalHandshakeRequiredHandler = onHandshakeRequired
        externalNoiseCallbacksLock.unlock()

        // `onPeerAuthenticated` is additive (the encryption service keeps an
        // array of handlers); `onHandshakeRequired` is a single slot.
        noiseService.onPeerAuthenticated = onPeerAuthenticated
        noiseService.onHandshakeRequired = onHandshakeRequired
    }

    func getCurrentBluetoothState() -> CBManagerState {
        return centralManager?.state ?? .unknown
    }

}
