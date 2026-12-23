//
// BLEMeshEngine+TransportOperations.swift
// bitchat
//
// Engine-side implementation of transport lifecycle, peer queries, private-media
// send-policy resolution, and Noise identity/session wrappers. Exposed through
// `BLEService+TransportConformance.swift`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation

extension BLEMeshEngine {
    func currentPeerSnapshots() -> [TransportPeerSnapshot] {
        peerRegistry.transportSnapshots(selfNickname: myNickname)
    }

    // MARK: Identity

    var myPeerID: PeerID { localIdentityState.snapshot().peerID }
    var myNickname: String { localIdentityState.snapshot().nickname }
    var myPeerIDData: Data { localIdentityState.snapshot().peerIDData }

    func setNickname(_ nickname: String) {
        localIdentityState.setNickname(nickname)
        sendAnnounce(forceSend: true)
    }

    // MARK: Lifecycle

    func startServices() {
        guard let lifecycleGeneration = capturePanicLifecycleGeneration() else { return }
        logStartupIdentityBanner()
        if gossipSyncManager == nil {
            restartGossipManager()
        }
        linkLayer.startRadio(lifecycleGeneration: lifecycleGeneration)

        engineScheduler.schedule(after: TransportConfig.bleInitialAnnounceDelaySeconds) { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(lifecycleGeneration) else { return }
            self.sendAnnounce(forceSend: true)
        }
    }

    func stopServices() {
        let localIdentity = localIdentityState.snapshot()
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

        if let data = leavePacket.toBinaryData(padding: false) {
            let leavePriority = BLEOutboundPacketPolicy.priority(for: leavePacket, data: data)
            linkLayer.sendLeaveFrameToActiveLinks(data, priority: leavePriority)
        }

        let deadline = Date().addingTimeInterval(TransportConfig.bleThreadSleepWriteShortDelaySeconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        shutdownRadioAndDisconnectPeripherals()
    }

    func stopServicesImmediatelyForPanic() {
        shutdownRadioAndDisconnectPeripherals()
    }

    func shutdownRadioAndDisconnectPeripherals() {
        linkLayer.shutdownRadioAndDisconnectPeripherals()
    }

    var lastAllPeersDisconnectedAt: Date? {
        peerRegistry.lastAllPeersDisconnectedAt
    }

    var lastCompletedEmptyInterval: MeshEmptyInterval? {
        peerRegistry.lastCompletedEmptyInterval
    }

    func emergencyDisconnectAll() {
        stopServices()
        clearEmergencySessionState()
    }

    func clearEmergencySessionState() {
        let cancelled = onEngine {
            let entries = outboundFragmentTransfers.removeAll().map {
                (id: $0.id, items: $0.workItems)
            }
            let pingTimeouts = meshPings.reset()
            peerRegistry.mutate { $0.removeAll() }
            fragmentAssemblyBuffer.removeAll()
            sourceRouteFailures = BLESourceRouteFailureCache()
            pendingNoiseSessionQueues.removeAll()
            pendingDirectedRelays.removeAll()
            linkBindings.removeAll()
            linkAuth.removeAll()
            return (transfers: entries, pingTimeouts: pingTimeouts)
        }

        for entry in cancelled.transfers {
            entry.items.forEach { $0.cancel() }
            TransferProgressManager.shared.cancel(id: entry.id)
        }
        cancelled.pingTimeouts.forEach { $0.cancel() }

        messageDeduplicator.reset()
        linkLayer.clearEmergencyPhysicalState()
        meshTopology.reset()
    }

    // MARK: Connectivity & Peers

    func isPeerConnected(_ peerID: PeerID) -> Bool {
        peerRegistry.isConnected(peerID)
    }

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        peerRegistry.isReachable(peerID, now: Date())
    }

    func canDeliverSecurely(to peerID: PeerID) -> Bool {
        noiseService.hasEstablishedSession(with: peerID.toShort())
    }

    func peerNickname(peerID: PeerID) -> String? {
        peerRegistry.nickname(for: peerID, connectedOnly: true)
    }

    func peerCapabilities(_ peerID: PeerID) -> PeerCapabilities {
        peerRegistry.capabilities(for: peerID)
    }

    // MARK: Private Media Send Policy

    func authenticatedPrivateMediaReceiptSessionGeneration(to peerID: PeerID) -> UUID? {
        let normalizedPeerID = peerID.toShort()
        let currentNoiseGeneration = noiseService.sessionGeneration(for: normalizedPeerID)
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
           noiseService.sessionGeneration(for: normalizedPeerID) == expectedSessionGeneration,
           let fingerprint = noiseService.getPeerFingerprint(normalizedPeerID),
           noiseService.sessionGeneration(for: normalizedPeerID) == expectedSessionGeneration {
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

        if state.sessionGeneration != currentNoiseGeneration {
            return .awaitingCapabilityProof
        }

        guard let fingerprint = privateMediaPolicyFingerprint(
            for: normalizedPeerID,
            expectedSessionGeneration: state.sessionGeneration
        ) ?? state.fingerprint else {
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
            if wasPreviouslyCapable,
               !timedOut.hadActiveWaiter,
               state.sessionGeneration != nil,
               privateMediaSessions.canProbePeerState(for: normalizedPeerID) {
                return .awaitingCapabilityProof
            }
            return wasPreviouslyCapable ? .blockedDowngrade : .legacyRequiresConsent
        }

        if state.capabilities.contains(.privateMedia) || wasPreviouslyCapable {
            return .awaitingCapabilityProof
        }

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
        if !expiration.deferredOutbound,
           noiseService.hasEstablishedSession(with: peerID) {
            sendPendingNoisePayloadsAfterHandshake(for: peerID)
        }
        completePrivateMediaPolicyResolution(expiration.completions, with: policy)
    }

    // MARK: Capabilities & Bridging

    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {
        guard localIdentityState.setCapability(capability, enabled: enabled) else { return }
        sendAnnounce(forceSend: true)
    }

    func reachableGatewayPeers() -> [PeerID] {
        peerRegistry.reachablePeers(advertising: .gateway, now: Date())
    }

    func reachableBridgePeers() -> [PeerID] {
        peerRegistry.reachablePeers(advertising: .bridge, now: Date())
    }

    func advertisedBridgeGeohash() -> String? {
        peerRegistry.advertisedBridgeGeohash(now: Date())
    }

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

    // MARK: Protocol Utilities & Noise Wrappers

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
        messageQueue.async { [weak self] in
            self?.initiateNoiseHandshake(with: normalizedPeerID)
        }
    }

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
        externalNoiseCallbacksLock.lock()
        externalPeerAuthenticatedHandlers.append(onPeerAuthenticated)
        externalHandshakeRequiredHandler = onHandshakeRequired
        externalNoiseCallbacksLock.unlock()

        noiseService.onPeerAuthenticated = onPeerAuthenticated
        noiseService.onHandshakeRequired = onHandshakeRequired
    }
}
