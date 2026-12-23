#if DEBUG
import BitFoundation
import CoreBluetooth
import Foundation

// Test-only forwarding shims delegating to `BLEMeshEngine` and `BLELinkLayer`.
extension BLEService {
    var bleQueue: DispatchQueue { linkLayer.bleQueue }
    var messageQueue: DispatchQueue { engine.messageQueue }
    var myPeerIDData: Data { engine.myPeerIDData }
    var noiseService: NoiseEncryptionService { engine.noiseService }
    var meshTopology: MeshTopologyTracker { engine.meshTopology }
    var peerRegistry: BLEPeerRegistryStore { engine.peerRegistry }
    var privateMediaSessions: BLEPrivateMediaSessionStore { engine.privateMediaSessions }
    var requestSyncManager: RequestSyncManager { engine.requestSyncManager }

    func getConnectedPeers() -> [PeerID] {
        engine.getConnectedPeers()
    }

    func signPacketForBroadcast(_ packet: BitchatPacket) -> BitchatPacket {
        engine.signPacketForBroadcast(packet)
    }

    func computeRoute(to peerID: PeerID) -> [Data]? {
        engine.computeRoute(to: peerID)
    }
    var courierStore: CourierStore {
        get { engine.courierStore }
        set { engine.courierStore = newValue }
    }
    var boardStore: BoardStore {
        get { engine.boardStore }
        set { engine.boardStore = newValue }
    }
    var courierDepositPolicy: @MainActor @Sendable (Data, Bool) -> CourierDepositTier? {
        get { engine.courierDepositPolicy }
        set { engine.courierDepositPolicy = newValue }
    }
    var _test_onOutboundPacket: (@Sendable (BitchatPacket) -> Void)? {
        get { engine._test_onOutboundPacket }
        set { engine._test_onOutboundPacket = newValue }
    }
    var _test_beforeReceivePacketHandoff: (@Sendable () -> Void)? {
        get { engine._test_beforeReceivePacketHandoff }
        set { engine._test_beforeReceivePacketHandoff = newValue }
    }
    var _test_onReceivePacketHandoff: (@Sendable () -> Void)? {
        get { engine._test_onReceivePacketHandoff }
        set { engine._test_onReceivePacketHandoff = newValue }
    }
    var _test_onPrivateMediaSessionReconciled: (@Sendable (PeerID) -> Void)? {
        get { engine._test_onPrivateMediaSessionReconciled }
        set { engine._test_onPrivateMediaSessionReconciled = newValue }
    }
    var _test_beforePrivateMediaDeferredSend: (@Sendable (String) -> Void)? {
        get { engine._test_beforePrivateMediaDeferredSend }
        set { engine._test_beforePrivateMediaDeferredSend = newValue }
    }
    var _test_beforeHandshakeRecoveryEnqueued: (@Sendable (PeerID) -> Void)? {
        get { engine._test_beforeHandshakeRecoveryEnqueued }
        set { engine._test_beforeHandshakeRecoveryEnqueued = newValue }
    }

    func onEngine<T>(_ body: () -> T) -> T {
        engine.onEngine(body)
    }

    func emitLinkEvent(_ event: BLELinkEvent) {
        engine.emitLinkEvent(event)
    }

    func handleLinkEvent(_ event: BLELinkEvent) -> [BLELinkEffect] {
        engine.handleLinkEvent(event)
    }

    func applyRouteIfAvailable(_ packet: BitchatPacket, to recipient: PeerID) -> BitchatPacket {
        engine.applyRouteIfAvailable(packet, to: recipient)
    }

    func _test_emitTransportEvent(_ event: TransportEvent) {
        engine.emitTransportEvent(event)
    }

    func nextServiceDiscoveryRetryDelay(forPeripheralID peripheralID: String) -> TimeInterval? {
        linkLayer.nextServiceDiscoveryRetryDelay(forPeripheralID: peripheralID)
    }

    var _test_isPanicIngressOpen: Bool {
        engine.capturePanicLifecycleGeneration() != nil
    }

    /// Queries the receipt store of the engine's OWN incoming-file store —
    /// the instance production lookups run against — so panic tests exercise
    /// the real wiring instead of a same-instance shortcut.
    func _test_privateMediaReceiptState(
        messageID: String
    ) -> BLEPrivateMediaReceiptState {
        engine.incomingFileStore.privateMediaReceiptState(messageID: messageID)
    }

    /// Models a CoreBluetooth delegate callback without requiring a physical
    /// peripheral. The callback itself runs on `bleQueue`, exactly where the
    /// panic radio-stop barrier must linearize it.
    func _test_handlePacketFromBLEQueue(
        _ packet: BitchatPacket,
        fromPeerID: PeerID
    ) {
        bleQueue.async { [weak self] in
            self?.engine.handleReceivedPacket(packet, from: fromPeerID)
        }
    }

    func _test_ingestFrame(_ packet: BitchatPacket, link: BLEIngressLinkID) {
        engine.emitLinkEvent(.frameDecoded(packet, link: link, linkDescription: "Simulated \(link)"))
    }

    func _test_forceAnnounce() {
        engine.onEngine { engine.sendAnnounceNow(forceSend: true) }
    }

    /// Clears the announce throttle's wall-clock debt — the simulator's
    /// stand-in for "enough real time has passed", since scheduler time
    /// cannot move the throttle's Date-based window. Deliberately NOT
    /// part of `_test_forceAnnounce`: the panic-rotation mesh test relies
    /// on the production panic path performing its own reset, and a
    /// blanket reset here would mask that regression.
    func _test_resetAnnounceThrottle() {
        engine.announceThrottle.reset()
    }

    func _test_fenceEngine() {
        engine.onEngine {}
    }

    func _test_emitTransportEvent(
        _ event: TransportEvent,
        completion: @escaping @Sendable () -> Void,
        finalization: @escaping @Sendable (TransportEventDeliveryOutcome) -> Void
    ) {
        engine.emitTransportEvent(
            event,
            completion: completion,
            finalization: finalization
        )
    }

    func _test_handlePacket(_ packet: BitchatPacket, fromPeerID: PeerID, preseedPeer: Bool = true, signingPublicKey: Data? = nil) {
        if preseedPeer {
            let normalizedID = PeerID(hexData: packet.senderID)
            engine.peerRegistry.mutate { registry in
                if var existing = registry.info(for: normalizedID) {
                    existing.isConnected = true
                    existing.isVerifiedNickname = true
                    if let signingPublicKey { existing.signingPublicKey = signingPublicKey }
                    existing.lastSeen = Date()
                    registry.upsert(existing)
                } else {
                    registry.upsert(BLEPeerInfo(
                        peerID: normalizedID,
                        nickname: "TestPeer_\(fromPeerID.id.prefix(4))",
                        isConnected: true,
                        noisePublicKey: packet.senderID,
                        signingPublicKey: signingPublicKey,
                        isVerifiedNickname: true,
                        lastSeen: Date()
                    ))
                }
            }
        }
        engine.handleReceivedPacket(packet, from: fromPeerID)
    }

    func _test_drainFragmentPipeline() async {
        await withCheckedContinuation { continuation in
            engine.messageQueue.async {
                // Reassembled packets are reinjected synchronously on
                // `messageQueue`; their UI delivery task is therefore already
                // enqueued before this later MainActor marker.
                Task { @MainActor in
                    continuation.resume()
                }
            }
        }
    }

    func _test_drainAllPipelines() async {
        let messageQueue = engine.messageQueue
        let bleQueue = linkLayer.bleQueue
        await withCheckedContinuation { continuation in
            messageQueue.async {
                bleQueue.async {
                    messageQueue.async {
                        Task { @MainActor in
                            continuation.resume()
                        }
                    }
                }
            }
        }
    }

    func _test_hasGossipPrekeyBundle(for peerID: PeerID) -> Bool {
        engine.gossipSyncManager?._hasPrekeyBundle(for: peerID) ?? false
    }

    var _test_pendingPrekeyBundleCount: Int {
        engine.onEngine { engine.pendingPrekeyBundles.count }
    }

    func _test_acceptsIngress(packet: BitchatPacket, boundPeerID: PeerID?) -> Bool {
        let claimedSenderID = PeerID(hexData: packet.senderID)
        guard case .success = BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: claimedSenderID,
            boundPeerID: boundPeerID,
            localPeerID: engine.myPeerID,
            directAnnounceTTL: engine.messageTTL
        ) else {
            return false
        }
        return true
    }

    func _test_recordIngressIfNew(packet: BitchatPacket, linkID: String) -> Bool {
        engine.recordIngressIfNew(
            messageID: BLEIngressLinkRegistry.messageID(for: packet),
            link: .central(linkID),
            peerID: PeerID(hexData: packet.senderID)
        )
    }

    func _test_bindCentral(_ centralUUID: String, to peerID: PeerID) {
        engine.onEngine { engine.linkBindings.bindCentral(centralUUID, to: peerID) }
    }

    func _test_centralBinding(_ centralUUID: String) -> PeerID? {
        engine.onEngine { engine.linkBindings.peer(forCentralUUID: centralUUID) }
    }

    func _test_linkBinding(_ link: BLEIngressLinkID) -> PeerID? {
        engine.onEngine { engine.linkBindings.boundPeer(for: link) }
    }

    func _test_knownPeerIDs() -> [PeerID] {
        engine.peerRegistry.peerIDs
    }

    func _test_markNoiseAuthenticatedCentral(_ centralUUID: String, to peerID: PeerID) {
        engine.onEngine {
            guard engine.linkBindings.peer(forCentralUUID: centralUUID) == peerID else { return }
            engine.linkAuth.markAuthenticated(.central(centralUUID), owner: peerID)
        }
    }

    func _test_isNoiseAuthenticatedCentral(_ centralUUID: String, for peerID: PeerID) -> Bool {
        engine.onEngine {
            engine.linkAuth.isAuthenticated(.central(centralUUID), for: peerID)
        }
    }

    func _test_seedConnectedPeer(
        _ peerID: PeerID,
        nickname: String,
        capabilities: PeerCapabilities? = nil,
        noisePublicKey: Data? = nil
    ) {
        engine.peerRegistry.mutate {
            $0.upsert(BLEPeerInfo(
                peerID: peerID,
                nickname: nickname,
                isConnected: true,
                noisePublicKey: noisePublicKey,
                signingPublicKey: nil,
                isVerifiedNickname: true,
                lastSeen: Date(),
                capabilities: capabilities ?? []
            ))
        }
    }

    func _test_noiseInitiateHandshake(with peerID: PeerID) throws -> Data {
        try engine.noiseService.initiateHandshake(with: peerID)
    }

    func _test_noiseProcessHandshakeMessage(from peerID: PeerID, message: Data) throws -> Data? {
        try engine.noiseService.processHandshakeMessage(from: peerID, message: message)
    }

    /// Expires the pending Noise responder handshake (and its rollback
    /// quarantine) now, so a test can inject a deadline no run can outlive
    /// instead of racing a short one through its setup handshake. Returns
    /// whether a timeout was armed.
    func _test_fireNoiseResponderTimeout(for peerID: PeerID) -> Bool {
        engine.noiseService._test_fireOrdinaryResponderTimeout(for: peerID)
    }

    func _test_enqueuePendingPrivateMessage(
        content: String,
        messageID: String,
        for peerID: PeerID
    ) {
        engine.onEngine {
            engine.pendingNoiseSessionQueues.appendPrivateMessage(
                content: content,
                messageID: messageID,
                for: peerID
            )
        }
    }

    func _test_enqueuePendingNoisePayload(
        _ payload: Data,
        transferId: String,
        for peerID: PeerID
    ) {
        guard engine.privateMediaTransferAdmissions.begin(transferId) == .admitted else { return }
        engine.onEngine {
            _ = engine.pendingNoiseSessionQueues.appendTypedPayload(
                payload,
                transferId: transferId,
                for: peerID
            )
        }
    }

    func _test_sendPendingNoisePayloadsAfterHandshake(for peerID: PeerID) {
        engine.sendPendingNoisePayloadsAfterHandshake(for: peerID)
    }

    func _test_hasPendingPrivateMediaPolicyResolution(for peerID: PeerID) -> Bool {
        engine.privateMediaSessions.hasPendingPolicyResolution(for: peerID.toShort())
    }

    func _test_forcePrivateMediaProofTimeout(for peerID: PeerID) {
        let normalizedPeerID = peerID.toShort()
        let target = engine.privateMediaSessions.proofTimeoutTarget(for: normalizedPeerID)
        guard let target else { return }
        engine.handlePrivateMediaProofTimeout(
            for: normalizedPeerID,
            fingerprint: target.fingerprint,
            sessionGeneration: target.generation,
            nonce: target.nonce
        )
    }

    func _test_privateMediaTransferState(
        transferId: String
    ) -> (admissionActive: Bool, pendingNoise: Bool, activeScheduler: Int, pendingScheduler: Int) {
        let scheduler = engine.onEngine {
            (
                engine.pendingNoiseSessionQueues.containsTypedPayload(transferId: transferId),
                engine.outboundFragmentTransfers.activeCount,
                engine.outboundFragmentTransfers.pendingCount
            )
        }
        return (
            engine.privateMediaTransferAdmissions.isActive(transferId),
            scheduler.0,
            scheduler.1,
            scheduler.2
        )
    }

    func _test_pendingTypedPayloadCount(for peerID: PeerID) -> Int {
        engine.onEngine {
            engine.pendingNoiseSessionQueues.typedPayloadCount(for: peerID)
        }
    }

    func _test_privateMediaAdmissionEntryCount() -> Int {
        engine.privateMediaTransferAdmissions.count
    }

    @discardableResult
    func _test_beginPrivateMediaAdmission(_ transferId: String, now: Date) -> Bool {
        engine.privateMediaTransferAdmissions.begin(transferId, now: now) == .admitted
    }

    func _test_isPrivateMediaAdmissionActive(_ transferId: String, now: Date) -> Bool {
        engine.privateMediaTransferAdmissions.isActive(transferId, now: now)
    }

    func _test_finishPrivateMediaAdmission(_ transferId: String) {
        engine.privateMediaTransferAdmissions.finish(transferId)
    }

    func _test_drainPrivateMediaSendPipeline() async {
        let queue = engine.messageQueue
        await withCheckedContinuation { continuation in
            queue.async {
                queue.async {
                    continuation.resume()
                }
            }
        }
    }

    func _test_broadcastPrivateMediaPacket(
        _ packet: BitchatPacket,
        transferId: String
    ) {
        engine.broadcastPacket(
            packet,
            transferId: transferId,
            requiresPrivateMediaAdmission: true
        )
    }

    func _test_drainNoiseMessagePipeline() async {
        await _test_drainPrivateMediaSendPipeline()
    }

    func _test_reconcileCurrentNoiseSession(for peerID: PeerID) {
        let normalizedPeerID = peerID.toShort()
        engine.messageQueue.async { [weak self] in
            guard let self,
                  let generation = self.engine.noiseService.sessionGeneration(
                    for: normalizedPeerID
                  ),
                  let fingerprint = self.engine.noiseService.getPeerFingerprint(
                    normalizedPeerID
                  ) else {
                return
            }
            self.engine.handleNoisePeerAuthenticated(
                peerID: normalizedPeerID,
                fingerprint: fingerprint,
                sessionGeneration: generation
            )
        }
    }

    /// Builds an authenticated-session packet from an exact typed plaintext.
    /// Compatibility tests use this to model Android's deployed 0x20 file
    /// payload and the short-lived 0x09 prerelease payload without exposing a
    /// production API that can emit the old value.
    func _test_makeEncryptedNoisePacket(_ typedPayload: Data, to peerID: PeerID) throws -> BitchatPacket {
        try engine.makeEncryptedNoisePacket(typedPayload, to: peerID)
    }

    static func _test_shouldRediscoverBitChatService(
        invalidatedServiceUUIDs: [CBUUID],
        cachedServiceUUIDs: [CBUUID]?
    ) -> Bool {
        BLELinkLayer.shouldRediscoverBitChatService(
            invalidatedServiceUUIDs: invalidatedServiceUUIDs,
            cachedServiceUUIDs: cachedServiceUUIDs
        )
    }
}
#endif
