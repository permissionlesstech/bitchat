//
// MockTransport.swift
// bitchatTests
//
// Mock Transport implementation for unit testing ChatViewModel.
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Combine
import CoreBluetooth
import BitFoundation
@testable import bitchat

/// Mock Transport implementation for testing ChatViewModel in isolation.
/// Records all method calls and allows test code to verify interactions.
final class MockTransport: Transport, PrivateMediaDeletionPersisting,
    MeshFileTransferring, MeshVerifying, MeshCourierTransporting,
    MeshDiagnosing, MeshPublicArchiving, MeshVoiceStreaming,
    MeshGroupMessaging, MeshBoardBroadcasting, MeshCashuPaying,
    MeshBackgroundLifecycleControlling, @unchecked Sendable {

    // MARK: - Protocol Properties

    weak var eventDelegate: TransportEventDelegate?
    weak var peerEventsDelegate: TransportPeerEventsDelegate?

    var myPeerID: PeerID = PeerID(str: "TESTPEER")
    var myNickname: String = "TestUser"

    private let peerSnapshotSubject = CurrentValueSubject<[TransportPeerSnapshot], Never>([])

    // MARK: - Recording Properties (for test assertions)

    private(set) var sentMessages: [(content: String, mentions: [String], messageID: String?, timestamp: Date?)] = []
    private(set) var sentPrivateMessages: [(content: String, peerID: PeerID, recipientNickname: String, messageID: String)] = []
    private(set) var sentReadReceipts: [(receipt: ReadReceipt, peerID: PeerID)] = []
    private(set) var sentDeliveryAcks: [(messageID: String, peerID: PeerID)] = []
    private(set) var sentFavoriteNotifications: [(peerID: PeerID, isFavorite: Bool)] = []
    private(set) var sentBroadcastFiles: [(packet: BitchatFilePacket, transferID: String)] = []
    private(set) var sentPrivateFiles: [(packet: BitchatFilePacket, peerID: PeerID, transferID: String)] = []
    private(set) var sentPrivateFileLegacyAllowances: [Bool] = []
    private(set) var cancelledTransfers: [String] = []
    private(set) var deletedPrivateMediaMessageIDBatches: [[String]] = []
    private(set) var deletedPrivateMediaRelativePaths: [
        [String: String]
    ] = []
    private(set) var sentVerifyChallenges: [(peerID: PeerID, noiseKeyHex: String, nonceA: Data)] = []
    private(set) var sentVerifyResponses: [(peerID: PeerID, noiseKeyHex: String, nonceA: Data)] = []
    private(set) var sentCourierMessages: [(content: String, messageID: String, recipientNoiseKey: Data, couriers: [PeerID])] = []
    private(set) var startServicesCallCount = 0
    private(set) var stopServicesCallCount = 0
    #if os(iOS)
    private(set) var prepareForSystemTerminationCallCount = 0
    private(set) var backgroundRestorationLaunches: [(centrals: [String], peripherals: [String])] = []
    #endif
    private(set) var backgroundMeshHealthRefreshCallCount = 0
    var lastAllPeersDisconnectedAt: Date?
    var lastCompletedEmptyInterval: MeshEmptyInterval?
    private(set) var emergencyDisconnectCallCount = 0
    private(set) var broadcastAnnounceCallCount = 0
    private(set) var triggeredHandshakes: [PeerID] = []
    private(set) var purgedArchivePeers: [PeerID] = []

    // MARK: - Configurable Mock State

    var connectedPeers: Set<PeerID> = []
    var reachablePeers: Set<PeerID> = []
    /// Mirrors `NostrTransport.canDeliverPromptly`: when `false`, `reachablePeers`
    /// still report reachable (known npub) while prompt delivery is unavailable
    /// (relays down / offline).
    var promptDelivery = true
    /// Peers with an established secure session. `nil` mirrors the protocol
    /// default (prompt delivery), so connected peers stay "secure" for tests
    /// that never care about the distinction.
    var securePeers: Set<PeerID>?
    var peerNicknames: [PeerID: String] = [:]
    var peerFingerprints: [PeerID: String] = [:]
    var peerNoiseStates: [PeerID: LazyHandshakeState] = [:]
    var privateMediaPolicies: [PeerID: PrivateMediaSendPolicy] = [:]
    var privateMediaReceiptSessionGenerations: [PeerID: UUID] = [:]
    var persistDeletedPrivateMediaResult = true
    var deferDeletedPrivateMediaPersistence = false
    private var pendingDeletedPrivateMediaCompletions: [
        @MainActor (Bool) -> Void
    ] = []
    /// Optional synchronous hook for send-ordering tests (for example, an ack
    /// arriving before the router's send call returns).
    var onSendPrivateMessage: (@MainActor @Sendable (_ messageID: String) -> Void)?
    private let mockKeychain = MockKeychain()

    // MARK: - Transport Protocol Implementation

    func currentPeerSnapshots() -> [TransportPeerSnapshot] {
        peerSnapshotSubject.value
    }

    func setNickname(_ nickname: String) {
        myNickname = nickname
    }

    func startServices() {
        startServicesCallCount += 1
    }

    func stopServices() {
        stopServicesCallCount += 1
    }

    func emergencyDisconnectAll() {
        emergencyDisconnectCallCount += 1
        connectedPeers.removeAll()
        reachablePeers.removeAll()
    }

    func isPeerConnected(_ peerID: PeerID) -> Bool {
        connectedPeers.contains(peerID)
    }

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        reachablePeers.contains(peerID) || connectedPeers.contains(peerID)
    }

    func canDeliverPromptly(to peerID: PeerID) -> Bool {
        isPeerReachable(peerID) && promptDelivery
    }

    func canDeliverSecurely(to peerID: PeerID) -> Bool {
        securePeers?.contains(peerID) ?? canDeliverPromptly(to: peerID)
    }

    func peerNickname(peerID: PeerID) -> String? {
        peerNicknames[peerID]
    }

    func getPeerNicknames() -> [PeerID: String] {
        peerNicknames
    }

    func getFingerprint(for peerID: PeerID) -> String? {
        peerFingerprints[peerID]
    }

    func getNoiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        peerNoiseStates[peerID] ?? .none
    }

    func triggerHandshake(with peerID: PeerID) {
        triggeredHandshakes.append(peerID)
    }

    func purgeArchivedPublicMessages(from peerID: PeerID) {
        purgedArchivePeers.append(peerID)
    }

    // Noise identity wrappers backed by a mock-keychain encryption service
    // (mirrors the previous `getNoiseService()` placeholder behavior: a real
    // identity, but no peer sessions). Exposed so tests can assert against
    // the same identity the wrappers use.
    private(set) lazy var mockNoiseService = NoiseEncryptionService(keychain: mockKeychain)

    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? {
        noiseSessionKeys[peerID] ?? mockNoiseService.getPeerPublicKeyData(peerID)
    }

    // MARK: - Cashu nearby payments

    /// Peers with an established Noise session: their static key, handshake hash and announced signing key.
    var noiseSessionKeys: [PeerID: Data] = [:]
    var handshakeHashes: [PeerID: Data] = [:]
    var announcedSigningKeys: [PeerID: Data] = [:]
    var capabilities: [PeerID: PeerCapabilities] = [:]
    private(set) var sentCashuPayloads: [(type: NoisePayloadType, payload: Data, peerID: PeerID)] = []
    private(set) var cashuBroadcasts: [(type: MessageType, payload: Data)] = []
    private(set) var clearedNoiseSessions: [PeerID] = []

    func sendCashuPayload(_ type: NoisePayloadType, _ payload: Data, to peerID: PeerID) {
        sentCashuPayloads.append((type, payload, peerID))
    }

    func broadcastCashu(_ type: MessageType, payload: Data) {
        cashuBroadcasts.append((type, payload))
    }

    func noiseHandshakeHash(for peerID: PeerID) -> Data? {
        handshakeHashes[peerID]
    }

    func clearNoiseSession(for peerID: PeerID) {
        clearedNoiseSessions.append(peerID)
    }

    func signingPublicKey(of peerID: PeerID) -> Data? {
        announcedSigningKeys[peerID]
    }

    func peerCapabilities(_ peerID: PeerID) -> PeerCapabilities {
        capabilities[peerID] ?? []
    }

    func noiseIdentityFingerprint() -> String {
        mockNoiseService.getIdentityFingerprint()
    }

    func noiseStaticPublicKeyData() -> Data {
        mockNoiseService.getStaticPublicKeyData()
    }

    func noiseSigningPublicKeyData() -> Data {
        mockNoiseService.getSigningPublicKeyData()
    }

    func noiseSignData(_ data: Data) -> Data? {
        mockNoiseService.signData(data)
    }

    func noiseVerifySignature(_ signature: Data, for data: Data, publicKey: Data) -> Bool {
        mockNoiseService.verifySignature(signature, for: data, publicKey: publicKey)
    }

    // MARK: - Messaging

    func sendMessage(_ content: String, mentions: [String]) {
        sentMessages.append((content, mentions, nil, nil))
    }

    func sendMessage(_ content: String, mentions: [String], messageID: String, timestamp: Date) {
        sentMessages.append((content, mentions, messageID, timestamp))
    }

    func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        sentPrivateMessages.append((content, peerID, recipientNickname, messageID))
        if let onSendPrivateMessage {
            MainActor.assumeIsolated {
                onSendPrivateMessage(messageID)
            }
        }
    }

    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {
        sentReadReceipts.append((receipt, peerID))
    }

    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        sentFavoriteNotifications.append((peerID, isFavorite))
    }

    func sendBroadcastAnnounce() {
        broadcastAnnounceCallCount += 1
    }

    func sendDeliveryAck(for messageID: String, to peerID: PeerID) {
        sentDeliveryAcks.append((messageID, peerID))
    }

    func sendFileBroadcast(_ packet: BitchatFilePacket, transferId: String) {
        sentBroadcastFiles.append((packet, transferId))
    }

    func sendFilePrivate(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool
    ) {
        sentPrivateFiles.append((packet, peerID, transferId))
        sentPrivateFileLegacyAllowances.append(allowLegacyFallback)
    }

    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy {
        privateMediaPolicies[peerID] ?? .encrypted
    }

    func authenticatedPrivateMediaReceiptSessionGeneration(
        to peerID: PeerID
    ) -> UUID? {
        privateMediaReceiptSessionGenerations[peerID]
    }

    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    ) {
        let policy = privateMediaPolicies[peerID] ?? .encrypted
        Task { @MainActor in completion(policy) }
    }

    func cancelTransfer(_ transferId: String) {
        cancelledTransfers.append(transferId)
    }

    private(set) var sentFileReceiptRetries: [(BitchatFilePacket, PeerID, String)] = []
    func sendFilePrivateReceiptRetry(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    ) {
        sentFileReceiptRetries.append((packet, peerID, transferId))
    }

    @MainActor
    func persistDeletedPrivateMedia(
        messageIDs: [String],
        payloadRelativePaths: [String: String],
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        deletedPrivateMediaMessageIDBatches.append(messageIDs)
        deletedPrivateMediaRelativePaths.append(payloadRelativePaths)
        if deferDeletedPrivateMediaPersistence {
            pendingDeletedPrivateMediaCompletions.append(completion)
        } else {
            completion(persistDeletedPrivateMediaResult)
        }
    }

    @MainActor
    func resolveNextDeletedPrivateMediaPersistence(
        _ result: Bool? = nil
    ) {
        guard !pendingDeletedPrivateMediaCompletions.isEmpty else { return }
        let completion = pendingDeletedPrivateMediaCompletions.removeFirst()
        completion(result ?? persistDeletedPrivateMediaResult)
    }

    /// Real store instance so view-model tests exercise the gated legacy
    /// unlink end to end (same Application Support tree the tests write to).
    let legacyIncomingFileStore = BLEIncomingFileStore()
    private(set) var removedLegacyPrivateMediaPaths: [String] = []

    func removeLegacyPrivateMediaPayload(relativePath: String) {
        removedLegacyPrivateMediaPaths.append(relativePath)
        legacyIncomingFileStore.removeLegacyIncomingFile(
            relativePath: relativePath
        )
    }

    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        sentVerifyChallenges.append((peerID, noiseKeyHex, nonceA))
    }

    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        sentVerifyResponses.append((peerID, noiseKeyHex, nonceA))
    }

    var courierSendResult = true
    func sendCourierMessage(_ content: String, messageID: String, recipientNoiseKey: Data, via couriers: [PeerID]) -> Bool {
        sentCourierMessages.append((content, messageID, recipientNoiseKey, couriers))
        return courierSendResult
    }

    // MARK: - Mesh Diagnostics

    private(set) var sentMeshPings: [PeerID] = []
    var meshPingResult: MeshPingResult?
    var meshPaths: [PeerID: [PeerID]] = [:]
    var meshTopologySnapshot: MeshTopologySnapshot?

    func sendMeshPing(to peerID: PeerID, completion: @escaping @MainActor @Sendable (MeshPingResult?) -> Void) {
        sentMeshPings.append(peerID)
        let result = meshPingResult
        Task { @MainActor in completion(result) }
    }

    func computeMeshPath(to peerID: PeerID) -> [PeerID]? {
        meshPaths[peerID]
    }

    func currentMeshTopology() -> MeshTopologySnapshot? {
        meshTopologySnapshot
    }

    // MARK: - Remaining mesh capabilities (recording stubs)

    private(set) var sentVouchAttestations: [(Data, PeerID)] = []
    func sendVouchAttestations(_ payload: Data, to peerID: PeerID) {
        sentVouchAttestations.append((payload, peerID))
    }

    var archivedPublicMessages: [ArchivedPublicMessage] = []
    private(set) var purgedAllArchived = false
    func collectArchivedPublicMessages(completion: @escaping @MainActor @Sendable ([ArchivedPublicMessage]) -> Void) {
        let archived = archivedPublicMessages
        Task { @MainActor in completion(archived) }
    }
    func purgeAllArchivedPublicMessages() {
        purgedAllArchived = true
    }

    private(set) var sentVoiceFrames: [(Data, PeerID)] = []
    private(set) var sentVoiceBroadcasts: [Data] = []
    func sendVoiceFrame(_ burstContent: Data, to peerID: PeerID) {
        sentVoiceFrames.append((burstContent, peerID))
    }
    func sendVoiceFrameBroadcast(_ burstContent: Data) {
        sentVoiceBroadcasts.append(burstContent)
    }

    private(set) var sentGroupInvites: [(Data, PeerID)] = []
    private(set) var sentGroupKeyUpdates: [(Data, PeerID)] = []
    private(set) var broadcastGroupMessages: [Data] = []
    func sendGroupInvite(_ statePayload: Data, to peerID: PeerID) {
        sentGroupInvites.append((statePayload, peerID))
    }
    func sendGroupKeyUpdate(_ statePayload: Data, to peerID: PeerID) {
        sentGroupKeyUpdates.append((statePayload, peerID))
    }
    func broadcastGroupMessage(_ envelope: Data) {
        broadcastGroupMessages.append(envelope)
    }

    private(set) var sentBoardPayloads: [Data] = []
    func sendBoardPayload(_ payload: Data) {
        sentBoardPayloads.append(payload)
    }

    // MARK: - Test Helpers

    /// Clears all recorded method calls for fresh assertions
    func resetRecordings() {
        sentMessages.removeAll()
        sentPrivateMessages.removeAll()
        sentReadReceipts.removeAll()
        sentDeliveryAcks.removeAll()
        sentFavoriteNotifications.removeAll()
        sentBroadcastFiles.removeAll()
        sentPrivateFiles.removeAll()
        cancelledTransfers.removeAll()
        deletedPrivateMediaMessageIDBatches.removeAll()
        deletedPrivateMediaRelativePaths.removeAll()
        sentVerifyChallenges.removeAll()
        sentVerifyResponses.removeAll()
        startServicesCallCount = 0
        stopServicesCallCount = 0
        #if os(iOS)
        prepareForSystemTerminationCallCount = 0
        backgroundRestorationLaunches.removeAll()
        #endif
        backgroundMeshHealthRefreshCallCount = 0
        emergencyDisconnectCallCount = 0
        broadcastAnnounceCallCount = 0
        triggeredHandshakes.removeAll()
    }

    private func emitEvent(_ event: TransportEvent) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                eventDelegate?.didReceiveTransportEvent(event)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.eventDelegate?.didReceiveTransportEvent(event)
            }
        }
    }

    #if os(iOS)
    func prepareForSystemTerminationPreservingRestoration() {
        prepareForSystemTerminationCallCount += 1
    }

    func noteBackgroundRestorationLaunch(
        centralIdentifiers: [String],
        peripheralIdentifiers: [String]
    ) {
        backgroundRestorationLaunches.append((centralIdentifiers, peripheralIdentifiers))
    }
    #endif

    func performBackgroundMeshHealthRefresh() {
        backgroundMeshHealthRefreshCallCount += 1
    }

    /// Simulates a peer connecting
    func simulateConnect(_ peerID: PeerID, nickname: String? = nil) {
        connectedPeers.insert(peerID)
        if let nickname = nickname {
            peerNicknames[peerID] = nickname
        }
        emitEvent(.peerConnected(peerID))
        emitEvent(.peerListUpdated(Array(connectedPeers)))
        publishPeerSnapshots()
    }

    /// Simulates a peer disconnecting
    func simulateDisconnect(_ peerID: PeerID) {
        connectedPeers.remove(peerID)
        peerNicknames.removeValue(forKey: peerID)
        emitEvent(.peerDisconnected(peerID))
        emitEvent(.peerListUpdated(Array(connectedPeers)))
        publishPeerSnapshots()
    }

    /// Simulates receiving a message
    func simulateIncomingMessage(_ message: BitchatMessage) {
        emitEvent(.messageReceived(message))
    }

    /// Simulates receiving a public message
    func simulateIncomingPublicMessage(
        from peerID: PeerID,
        nickname: String,
        content: String,
        timestamp: Date = Date(),
        messageID: String? = nil
    ) {
        emitEvent(.publicMessageReceived(
            peerID: peerID,
            nickname: nickname,
            content: content,
            timestamp: timestamp,
            messageID: messageID
        ))
    }

    /// Simulates Bluetooth state change
    func simulateBluetoothStateChange(_ state: CBManagerState) {
        emitEvent(.bluetoothStateUpdated(state))
    }

    /// Updates the peer snapshot publisher
    func updatePeerSnapshots(_ snapshots: [TransportPeerSnapshot]) {
        peerSnapshotSubject.send(snapshots)
        Task { @MainActor [weak self] in
            self?.peerEventsDelegate?.didUpdatePeerSnapshots(snapshots)
        }
    }

    private func publishPeerSnapshots() {
        let now = Date()
        let snapshots = connectedPeers.map { peerID in
            TransportPeerSnapshot(
                peerID: peerID,
                nickname: peerNicknames[peerID] ?? "",
                isConnected: true,
                noisePublicKey: Data(hexString: peerID.bare),
                lastSeen: now
            )
        }
        updatePeerSnapshots(snapshots)
    }
}
