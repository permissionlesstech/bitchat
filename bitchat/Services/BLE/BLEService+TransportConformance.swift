//
// BLEService+TransportConformance.swift
// bitchat
//
// Thin `Transport`, `PrivateMediaDeletionPersisting`, and `Mesh*` capability
// protocol conformances on `BLEService`, forwarding cleanly into
// `BLEMeshEngine` (`messageQueue`) and `BLELinkLayer` (`bleQueue`).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

extension BLEService: Transport {

    // MARK: Delegates

    var eventDelegate: TransportEventDelegate? {
        get { engine.eventDelegate }
        set { engine.eventDelegate = newValue }
    }

    var peerEventsDelegate: TransportPeerEventsDelegate? {
        get { engine.peerEventsDelegate }
        set { engine.peerEventsDelegate = newValue }
    }

    func currentPeerSnapshots() -> [TransportPeerSnapshot] {
        engine.currentPeerSnapshots()
    }

    // MARK: Identity

    var myPeerID: PeerID { engine.myPeerID }
    var myNickname: String { engine.myNickname }

    func setNickname(_ nickname: String) {
        engine.setNickname(nickname)
    }

    // MARK: Lifecycle

    func startServices() {
        engine.startServices()
    }

    func stopServices() {
        engine.stopServices()
    }

    func emergencyDisconnectAll() {
        engine.emergencyDisconnectAll()
    }

    // MARK: Connectivity & Peers

    func isPeerConnected(_ peerID: PeerID) -> Bool {
        engine.isPeerConnected(peerID)
    }

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        engine.isPeerReachable(peerID)
    }

    func canDeliverSecurely(to peerID: PeerID) -> Bool {
        engine.canDeliverSecurely(to: peerID)
    }

    func peerNickname(peerID: PeerID) -> String? {
        engine.peerNickname(peerID: peerID)
    }

    func getPeerNicknames() -> [PeerID: String] {
        engine.getPeerNicknames()
    }

    func peerCapabilities(_ peerID: PeerID) -> PeerCapabilities {
        engine.peerCapabilities(peerID)
    }

    // MARK: Protocol Utilities & Noise Wrappers

    func getFingerprint(for peerID: PeerID) -> String? {
        engine.getFingerprint(for: peerID)
    }

    func getNoiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        engine.getNoiseSessionState(for: peerID)
    }

    func triggerHandshake(with peerID: PeerID) {
        engine.triggerHandshake(with: peerID)
    }

    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? {
        engine.noiseSessionPublicKeyData(for: peerID)
    }

    func noiseIdentityFingerprint() -> String {
        engine.noiseIdentityFingerprint()
    }

    func noiseStaticPublicKeyData() -> Data {
        engine.noiseStaticPublicKeyData()
    }

    func noiseSigningPublicKeyData() -> Data {
        engine.noiseSigningPublicKeyData()
    }

    func noiseSignData(_ data: Data) -> Data? {
        engine.noiseSignData(data)
    }

    func noiseVerifySignature(_ signature: Data, for data: Data, publicKey: Data) -> Bool {
        engine.noiseVerifySignature(signature, for: data, publicKey: publicKey)
    }

    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {
        engine.installNoiseSessionCallbacks(
            onPeerAuthenticated: onPeerAuthenticated,
            onHandshakeRequired: onHandshakeRequired
        )
    }

    func addPeerAuthenticatedObserver(_ handler: @escaping (PeerID, String) -> Void) {
        engine.addPeerAuthenticatedObserver(handler)
    }

    // MARK: Messaging

    func sendMessage(_ content: String, mentions: [String]) {
        engine.sendMessage(content, mentions: mentions)
    }

    func sendMessage(_ content: String, mentions: [String], messageID: String, timestamp: Date) {
        engine.sendMessage(content, mentions: mentions, messageID: messageID, timestamp: timestamp)
    }

    func sendPrivateMessage(
        _ content: String,
        to peerID: PeerID,
        recipientNickname: String,
        messageID: String
    ) {
        _ = recipientNickname
        engine.sendPrivateMessage(
            content,
            to: peerID,
            messageID: messageID
        )
    }

    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {
        engine.sendReadReceipt(receipt, to: peerID)
    }

    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        engine.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
    }

    func sendBroadcastAnnounce() {
        engine.sendBroadcastAnnounce()
    }

    func sendDeliveryAck(for messageID: String, to peerID: PeerID) {
        engine.sendDeliveryAck(for: messageID, to: peerID)
    }
}

// MARK: - Capability Protocol Forwarding

extension BLEService {

    // MARK: PendingPrivateMessageTransport

    func sendPrivateMessage(
        _ content: String,
        to peerID: PeerID,
        messageID: String,
        expiresAt: Date = Date().addingTimeInterval(PrivateMessageRetention.lifetime)
    ) {
        engine.sendPrivateMessage(content, to: peerID, messageID: messageID, expiresAt: expiresAt)
    }

    func cancelPendingPrivateMessage(_ messageID: String, for peerID: PeerID) {
        engine.cancelPendingPrivateMessage(messageID, for: peerID)
    }

    // MARK: BluetoothStateReporting

    func getCurrentBluetoothState() -> CBManagerState {
        linkLayer.currentBluetoothState
    }

    // MARK: MeshBackgroundLifecycleControlling

    var lastAllPeersDisconnectedAt: Date? {
        engine.lastAllPeersDisconnectedAt
    }

    var lastCompletedEmptyInterval: MeshEmptyInterval? {
        engine.lastCompletedEmptyInterval
    }

    #if os(iOS)
    func prepareForSystemTerminationPreservingRestoration() {
        engine.persistGossipArchiveNow()
        linkLayer.prepareForSystemTerminationPreservingRestoration()
    }

    func noteBackgroundRestorationLaunch(
        centralIdentifiers: [String],
        peripheralIdentifiers: [String]
    ) {
        SecureLogger.info(
            "♻️ Background launch restoration: centrals=\(centralIdentifiers) peripherals=\(peripheralIdentifiers)",
            category: .ble
        )
        guard !engine.isPanicSuspended else { return }
        linkLayer.initializeBluetoothManagersIfNeeded()
        linkLayer.extendBackgroundWakeIfNeeded(reason: "launch-restore")
    }
    #endif

    func performBackgroundMeshHealthRefresh() {
        linkLayer.performBackgroundMeshHealthRefresh()
    }

    // MARK: PanicResettingTransport

    func suspendForPanicReset() {
        engine.suspendForPanicReset()
    }

    func completePanicReset(restartServices: Bool) {
        engine.completePanicReset(restartServices: restartServices)
    }

    func resetIdentityForPanic(currentNickname: String, restartServices: Bool = true) {
        engine.resetIdentityForPanic(currentNickname: currentNickname, restartServices: restartServices)
    }

    // MARK: MeshFileTransferring

    func sendFileBroadcast(_ packet: BitchatFilePacket, transferId: String) {
        engine.sendFileBroadcast(packet, transferId: transferId)
    }

    func sendFilePrivate(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool = false
    ) {
        engine.sendFilePrivate(
            packet,
            to: peerID,
            transferId: transferId,
            allowLegacyFallback: allowLegacyFallback
        )
    }

    func sendFilePrivateReceiptRetry(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    ) {
        engine.sendFilePrivateReceiptRetry(packet, to: peerID, transferId: transferId)
    }

    func cancelTransfer(_ transferId: String) {
        engine.cancelTransfer(transferId)
    }

    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy {
        engine.privateMediaSendPolicy(to: peerID)
    }

    func authenticatedPrivateMediaReceiptSessionGeneration(to peerID: PeerID) -> UUID? {
        engine.authenticatedPrivateMediaReceiptSessionGeneration(to: peerID)
    }

    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    ) {
        engine.resolvePrivateMediaSendPolicy(to: peerID, completion: completion)
    }

    // MARK: MeshVoiceStreaming

    func sendVoiceFrame(_ burstContent: Data, to peerID: PeerID) {
        engine.sendVoiceFrame(burstContent, to: peerID)
    }

    func sendVoiceFrameBroadcast(_ burstContent: Data) {
        engine.sendVoiceFrameBroadcast(burstContent)
    }

    // MARK: MeshCourierTransporting

    @discardableResult
    func sendCourierMessage(
        _ content: String,
        messageID: String,
        recipientNoiseKey: Data,
        via couriers: [PeerID]
    ) -> Bool {
        engine.sendCourierMessage(
            content,
            messageID: messageID,
            recipientNoiseKey: recipientNoiseKey,
            via: couriers
        )
    }

    @MainActor
    @discardableResult
    func bridgeCourierMessageOverExternalRadio(
        _ content: String,
        messageID: String,
        recipientNoiseKey: Data,
        isWithdrawn: @escaping @MainActor @Sendable () -> Bool,
        onCompletion: (@MainActor @Sendable (Bool) -> Void)?
    ) -> Bool {
        engine.bridgeCourierMessageOverExternalRadio(
            content,
            messageID: messageID,
            recipientNoiseKey: recipientNoiseKey,
            isWithdrawn: isWithdrawn,
            onCompletion: onCompletion
        )
    }

    @MainActor
    func flushCarriedCourierEnvelopesToExternalRadio() {
        engine.flushCarriedCourierEnvelopesToExternalRadio()
    }

    // MARK: MeshGroupMessaging

    func sendGroupInvite(_ statePayload: Data, to peerID: PeerID) {
        engine.sendGroupInvite(statePayload, to: peerID)
    }

    func sendGroupKeyUpdate(_ statePayload: Data, to peerID: PeerID) {
        engine.sendGroupKeyUpdate(statePayload, to: peerID)
    }

    func broadcastGroupMessage(_ envelope: Data) {
        engine.broadcastGroupMessage(envelope)
    }

    func sendNostrRouteExchange(_ payload: Data, to peerID: PeerID) {
        engine.sendNostrRouteExchange(payload, to: peerID)
    }

    func discardPendingNostrRouteExchanges() {
        engine.discardPendingNostrRouteExchanges()
    }

    // MARK: MeshBoardBroadcasting

    func sendBoardPayload(_ payload: Data) {
        engine.sendBoardPayload(payload)
    }

    // MARK: MeshDiagnosing

    func sendMeshPing(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (MeshPingResult?) -> Void
    ) {
        engine.sendMeshPing(to: peerID, completion: completion)
    }

    func computeMeshPath(to peerID: PeerID) -> [PeerID]? {
        engine.computeMeshPath(to: peerID)
    }

    func currentMeshTopology() -> MeshTopologySnapshot? {
        engine.currentMeshTopology()
    }

    // MARK: MeshVerifying

    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        engine.sendVerifyChallenge(to: peerID, noiseKeyHex: noiseKeyHex, nonceA: nonceA)
    }

    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        engine.sendVerifyResponse(to: peerID, noiseKeyHex: noiseKeyHex, nonceA: nonceA)
    }

    func sendVouchAttestations(_ payload: Data, to peerID: PeerID) {
        engine.sendVouchAttestations(payload, to: peerID)
    }

    // MARK: MeshPublicArchiving

    func collectArchivedPublicMessages(
        completion: @escaping @MainActor @Sendable ([ArchivedPublicMessage]) -> Void
    ) {
        engine.collectArchivedPublicMessages(completion: completion)
    }

    func purgeArchivedPublicMessages(from peerID: PeerID) {
        engine.purgeArchivedPublicMessages(from: peerID)
    }

    func purgeAllArchivedPublicMessages() {
        engine.purgeAllArchivedPublicMessages()
    }

    // MARK: MeshBridgingTransport

    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {
        engine.setLocalCapability(capability, enabled: enabled)
    }

    func setLocalBridgeGeohash(_ cell: String?) {
        engine.setLocalBridgeGeohash(cell)
    }

    func advertisedBridgeGeohash() -> String? {
        engine.advertisedBridgeGeohash()
    }

    func reachableGatewayPeers() -> [PeerID] {
        engine.reachableGatewayPeers()
    }

    func reachableBridgePeers() -> [PeerID] {
        engine.reachableBridgePeers()
    }

    @discardableResult
    func sendNostrCarrier(_ payload: Data, to gatewayPeer: PeerID) -> Bool {
        engine.sendNostrCarrier(payload, to: gatewayPeer)
    }

    func broadcastNostrCarrier(_ payload: Data) {
        engine.broadcastNostrCarrier(payload)
    }

    var onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)? {
        get { engine.onNostrCarrierPacket }
        set { engine.onNostrCarrierPacket = newValue }
    }

    func sealBridgeCourierEnvelope(
        _ content: String,
        messageID: String,
        recipientNoiseKey: Data
    ) -> CourierEnvelope? {
        engine.sealBridgeCourierEnvelope(
            content,
            messageID: messageID,
            recipientNoiseKey: recipientNoiseKey
        )
    }

    @discardableResult
    func openBridgedCourierEnvelope(_ envelope: CourierEnvelope) -> Bool {
        engine.openBridgedCourierEnvelope(envelope)
    }

    @discardableResult
    func deliverBridgedEnvelope(_ envelope: CourierEnvelope, to peerID: PeerID) -> Bool {
        engine.deliverBridgedEnvelope(envelope, to: peerID)
    }

    func verifiedPeersWithNoiseKeys() -> [(peerID: PeerID, noiseKey: Data)] {
        engine.verifiedPeersWithNoiseKeys()
    }

    var onVerifiedPeerAnnounce: (@Sendable (_ peerID: PeerID) -> Void)? {
        get { engine.onVerifiedPeerAnnounce }
        set { engine.onVerifiedPeerAnnounce = newValue }
    }

    // MARK: MeshTriBandTransporting

    func peerAdvertisesCapability(_ capability: PeerCapabilities, peerID: PeerID) -> Bool {
        engine.peerAdvertisesCapability(capability, peerID: peerID)
    }

    func reachablePeers(advertising capability: PeerCapabilities) -> [PeerID] {
        engine.reachablePeers(advertising: capability)
    }

    func sendUWBHandshake(_ payload: Data, to peerID: PeerID) {
        engine.sendUWBHandshake(payload, to: peerID)
    }

    func sendWiFiBulkOffer(_ payload: Data, to peerID: PeerID) {
        engine.sendWiFiBulkOffer(payload, to: peerID)
    }

    func sendWiFiBulkAccept(_ payload: Data, to peerID: PeerID) {
        engine.sendWiFiBulkAccept(payload, to: peerID)
    }

    func cancelPendingTriBandPayloads(for peerID: PeerID) {
        engine.cancelPendingTriBandPayloads(for: peerID)
    }

    func deliverExternalPrivateFile(
        _ filePacket: BitchatFilePacket,
        from peerID: PeerID,
        transferID: String
    ) {
        engine.deliverExternalPrivateFile(filePacket, from: peerID, transferID: transferID)
    }

    func injectExternalMeshPacket(_ packet: BitchatPacket) {
        engine.injectExternalMeshPacket(packet)
    }

    var onOutboundMeshPacketForBridge: (
        @MainActor @Sendable (
            _ packet: BitchatPacket,
            _ allowEviction: Bool,
            _ isWithdrawn: (@MainActor @Sendable () -> Bool)?,
            _ onCompletion: (@MainActor @Sendable (Bool) -> Void)?
        ) -> LoRaBridgeEnqueueResult
    )? {
        get { engine.onOutboundMeshPacketForBridge }
        set { engine.onOutboundMeshPacketForBridge = newValue }
    }
}

// MARK: - PrivateMediaDeletionPersisting

extension BLEService: PrivateMediaDeletionPersisting {
    @MainActor
    func persistDeletedPrivateMedia(
        messageIDs: [String],
        payloadRelativePaths: [String: String],
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        engine.persistDeletedPrivateMedia(
            messageIDs: messageIDs,
            payloadRelativePaths: payloadRelativePaths,
            completion: completion
        )
    }

    @MainActor
    func removeLegacyPrivateMediaPayload(relativePath: String) {
        engine.removeLegacyPrivateMediaPayload(relativePath: relativePath)
    }
}
