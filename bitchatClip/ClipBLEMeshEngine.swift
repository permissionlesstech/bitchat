//
// ClipBLEMeshEngine.swift
// bitchatClip
//
// Foreground-only dual-role CoreBluetooth + Noise XX mesh engine for the
// BitChat App Clip. Speaks the exact BitChat wire protocol (BinaryProtocol,
// Ed25519-signed Announces & public messages, GCS RequestSync catch-up,
// Noise XX 1:1 private DMs, and MTU fragmentation) without background modes
// or CoreBluetooth state restoration identifiers.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import CryptoKit
import Foundation
import Observation

struct ClipMeshPeer: Identifiable, Equatable, Sendable {
    let peerID: PeerID
    var nickname: String
    var noisePublicKey: Data
    var signingPublicKey: Data
    var nostrNpub: String?
    var isConnected: Bool
    var isNoiseEstablished: Bool
    var isVerifiedInvite: Bool
    var lastSeen: Date

    var id: String { peerID.id }
    var fingerprint: String { noisePublicKey.sha256Fingerprint() }
}

struct ClipChatMessage: Identifiable, Equatable, Sendable {
    let id: String
    let senderPeerID: PeerID
    let senderNickname: String
    /// `nil` for Nearby `#mesh` broadcast; 16-hex short peer ID for a 1:1 BLE DM.
    let privatePeerID: PeerID?
    let content: String
    let timestamp: Date
    let isFromSelf: Bool
    var isDelivered: Bool
}

// MARK: - Off-Main BLE + Noise Transport

private final class ClipBLEMeshTransport: NSObject, @unchecked Sendable {
    #if DEBUG
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5A")
    #else
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C")
    #endif
    static let characteristicUUID = CBUUID(string: "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")

    private static let defaultTTL: UInt8 = 7
    private static let maxCentralConnections = 6
    private static let maxSeenPacketIDs = 1024
    private static let maxPendingNotifications = 256
    private static let maxPendingWritesPerPeripheral = 256
    private static let maxBLEChunkBytes = 460
    /// Directed v1 frame overhead: 14-byte header + 8-byte sender + 8-byte recipient + 13-byte fragment header.
    private static let fragmentFrameOverhead =
        BinaryProtocol.v1HeaderSize + BinaryProtocol.senderIDSize + BinaryProtocol.recipientIDSize + 13

    let identity: ClipIdentityStore
    private let bleQueue = DispatchQueue(label: "chat.bitchat.clip.ble", qos: .userInitiated)
    private let meshQueue = DispatchQueue(label: "chat.bitchat.clip.mesh", qos: .userInitiated)

    // CoreBluetooth state (bleQueue-owned)
    private var centralManager: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var localCharacteristic: CBMutableCharacteristic?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var connectingPeripherals: Set<UUID> = []
    private var connectedPeripherals: [UUID: (peripheral: CBPeripheral, characteristic: CBCharacteristic?)] = [:]
    private var subscribedCentrals: [UUID: CBCentral] = [:]
    private var notificationAssemblers: [UUID: NotificationStreamAssembler] = [:]
    private var inboundWriteBuffer = BLEInboundWriteBuffer()
    private var pendingNotifications: [(data: Data, centrals: [CBCentral]?)] = []
    private var pendingWritesByPeripheral: [UUID: [Data]] = [:]
    private var isForeground = true

    // Protocol & crypto state (meshQueue-owned)
    private let noiseManager: NoiseSessionManager
    private var meshNickname: String
    private var knownPeersByID: [PeerID: ClipMeshPeer] = [:]
    private var seenPacketIDs: Set<String> = []
    private var seenPacketOrder: [String] = []
    private var syncedPeers: Set<PeerID> = []
    private var fragmentBuffer = BLEFragmentAssemblyBuffer()
    private var pendingPrivateMessages: [PeerID: [(id: String, content: String)]] = [:]
    private var periodicTimer: DispatchSourceTimer?

    // UI callbacks (invoked on MainActor)
    var onBluetoothStateChanged: (@MainActor @Sendable (CBManagerState) -> Void)?
    var onPeersUpdated: (@MainActor @Sendable ([ClipMeshPeer]) -> Void)?
    var onPublicMessageReceived: (@MainActor @Sendable (ClipChatMessage) -> Void)?
    var onPrivateMessageReceived: (@MainActor @Sendable (ClipChatMessage, PeerID) -> Void)?
    var onPrivateMessageDelivered: (@MainActor @Sendable (String, PeerID) -> Void)?

    init(identity: ClipIdentityStore, initialNickname: String) {
        self.identity = identity
        self.meshNickname = initialNickname
        self.noiseManager = NoiseSessionManager(
            localStaticKey: identity.noiseStaticKey,
            keychain: identity.keychain
        )
        super.init()
        configureNoiseCallbacks()
    }

    func seedVerifiedPeer(_ verified: ClipVerifiedInvitePeer) {
        let peerID = verified.shortPeerID
        let seed = ClipMeshPeer(
            peerID: peerID,
            nickname: verified.nickname,
            noisePublicKey: verified.noisePublicKey,
            signingPublicKey: verified.signingPublicKey,
            nostrNpub: verified.nostrNpub,
            isConnected: false,
            isNoiseEstablished: false,
            isVerifiedInvite: true,
            lastSeen: Date()
        )
        meshQueue.async { [weak self] in
            guard let self else { return }
            if var existing = self.knownPeersByID[peerID] {
                existing.isVerifiedInvite = true
                existing.nostrNpub = verified.nostrNpub
                self.knownPeersByID[peerID] = existing
            } else {
                self.knownPeersByID[peerID] = seed
            }
            self.publishPeersSnapshot()
        }
    }

    func start(nickname: String) {
        meshQueue.async { [weak self] in
            self?.meshNickname = nickname
        }
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.centralManager == nil && self.peripheralManager == nil {
                // App Clips cannot declare background BLE modes, so we MUST pass
                // `options: nil` (no CoreBluetooth RestoreIdentifierKey).
                self.centralManager = CBCentralManager(delegate: self, queue: self.bleQueue, options: nil)
                self.peripheralManager = CBPeripheralManager(delegate: self, queue: self.bleQueue, options: nil)
            } else {
                self.meshQueue.async { [weak self] in
                    self?.sendAnnounce()
                }
            }
        }
        startMaintenanceTimer()
    }

    func updateNickname(_ nickname: String) {
        meshQueue.async { [weak self] in
            self?.meshNickname = nickname
            self?.sendAnnounce()
        }
    }

    func setForeground(_ active: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isForeground = active
            guard self.centralManager != nil || self.peripheralManager != nil else { return }
            if active {
                if let cm = self.centralManager, cm.state == .poweredOn, !cm.isScanning {
                    cm.scanForPeripherals(
                        withServices: [Self.serviceUUID],
                        options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
                    )
                }
                if let pm = self.peripheralManager, pm.state == .poweredOn, !pm.isAdvertising, self.localCharacteristic != nil {
                    pm.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
                }
                self.meshQueue.async { [weak self] in
                    self?.sendAnnounce()
                }
            } else {
                self.centralManager?.stopScan()
                if self.peripheralManager?.isAdvertising == true {
                    self.peripheralManager?.stopAdvertising()
                }
            }
        }
    }

    func sendPublicMessage(content: String, timestamp: Date) {
        meshQueue.async { [weak self] in
            guard let self else { return }
            let packet = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: self.identity.peerIDData,
                recipientID: nil,
                timestamp: UInt64(timestamp.timeIntervalSince1970 * 1000),
                payload: Data(content.utf8),
                signature: nil,
                ttl: Self.defaultTTL,
                version: 1
            )
            guard let signed = self.identity.signPacket(packet) else { return }
            self.markPacketSeen(self.packetDedupKey(signed))
            self.transmitPacket(signed)
        }
    }

    func sendPrivateMessage(id: String, content: String, to peerID: PeerID) {
        let shortPeer = peerID.toShort()
        meshQueue.async { [weak self] in
            self?.sendOrQueuePrivateMessage(id: id, content: content, to: shortPeer)
        }
    }

    func ensureNoiseHandshake(with peerID: PeerID) {
        let shortPeer = peerID.toShort()
        meshQueue.async { [weak self] in
            self?.initiateHandshakeIfNeeded(with: shortPeer)
        }
    }

    // MARK: - Maintenance

    private func startMaintenanceTimer() {
        meshQueue.async { [weak self] in
            guard let self, self.periodicTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.meshQueue)
            timer.schedule(deadline: .now() + 8, repeating: 12)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let now = Date()
                let staleCutoff = now.addingTimeInterval(-35)
                var changed = false
                for (id, var peer) in self.knownPeersByID where peer.isConnected && peer.lastSeen < staleCutoff {
                    peer.isConnected = false
                    self.knownPeersByID[id] = peer
                    changed = true
                }
                _ = self.fragmentBuffer.removeExpired(before: now.addingTimeInterval(-30))
                if changed {
                    self.publishPeersSnapshot()
                }
                self.sendAnnounce()
            }
            timer.resume()
            self.periodicTimer = timer
        }
    }

    // MARK: - Noise XX (meshQueue)

    private func configureNoiseCallbacks() {
        noiseManager.onSessionEstablished = { [weak self] peerID, remoteStaticKey, _ in
            guard let self else { return }
            let shortPeer = peerID.toShort()
            let remoteKeyData = remoteStaticKey.rawRepresentation
            self.meshQueue.async { [weak self] in
                guard let self else { return }
                if var peer = self.knownPeersByID[shortPeer] {
                    peer.isNoiseEstablished = true
                    peer.isConnected = true
                    peer.lastSeen = Date()
                    self.knownPeersByID[shortPeer] = peer
                } else {
                    self.knownPeersByID[shortPeer] = ClipMeshPeer(
                        peerID: shortPeer,
                        nickname: "peer-\(shortPeer.id.prefix(4))",
                        noisePublicKey: remoteKeyData,
                        signingPublicKey: Data(repeating: 0, count: 32),
                        nostrNpub: nil,
                        isConnected: true,
                        isNoiseEstablished: true,
                        isVerifiedInvite: false,
                        lastSeen: Date()
                    )
                }
                self.publishPeersSnapshot()
                self.sendAuthenticatedPeerState(to: shortPeer)
                self.flushPendingPrivateMessages(for: shortPeer)
            }
        }
    }

    private func sendAuthenticatedPeerState(to peerID: PeerID) {
        let state = ClipAuthenticatedPeerState(
            capabilities: PeerCapabilities(),
            signingPublicKey: identity.signingPublicKeyData
        )
        guard let encoded = state.encode() else { return }
        let payload = NoisePayload(type: .authenticatedPeerState, data: encoded).encode()
        sendEncryptedNoisePayload(payload, to: peerID)
    }

    private func initiateHandshakeIfNeeded(with peerID: PeerID) {
        let shortPeer = peerID.toShort()
        if let session = noiseManager.getSession(for: shortPeer) {
            switch session.getState() {
            case .established, .handshaking:
                return
            case .uninitialized:
                break
            }
        }
        do {
            let handshakeData = try noiseManager.initiateHandshake(with: shortPeer)
            sendNoiseHandshake(handshakeData, to: shortPeer)
        } catch {
            SecureLogger.debug("Clip Noise handshake already in progress or deferred: \(error)", category: .noise)
        }
    }

    private func sendOrQueuePrivateMessage(id: String, content: String, to peerID: PeerID) {
        let shortPeer = peerID.toShort()
        if let session = noiseManager.getSession(for: shortPeer), session.isEstablished() {
            guard let pm = ClipPrivateMessagePacket(messageID: id, content: content).encode() else { return }
            let typed = NoisePayload(type: .privateMessage, data: pm).encode()
            sendEncryptedNoisePayload(typed, to: shortPeer)
        } else {
            pendingPrivateMessages[shortPeer, default: []].append((id: id, content: content))
            initiateHandshakeIfNeeded(with: shortPeer)
        }
    }

    private func flushPendingPrivateMessages(for peerID: PeerID) {
        let shortPeer = peerID.toShort()
        guard let queued = pendingPrivateMessages.removeValue(forKey: shortPeer), !queued.isEmpty else {
            return
        }
        for item in queued {
            guard let pm = ClipPrivateMessagePacket(messageID: item.id, content: item.content).encode() else { continue }
            let typed = NoisePayload(type: .privateMessage, data: pm).encode()
            sendEncryptedNoisePayload(typed, to: shortPeer)
        }
    }

    private func sendNoiseHandshake(_ data: Data, to peerID: PeerID) {
        guard let recipientData = Data(hexString: peerID.toShort().id) else { return }
        let packet = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: identity.peerIDData,
            recipientID: recipientData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: data,
            signature: nil,
            ttl: Self.defaultTTL,
            version: 1
        )
        transmitPacket(packet)
    }

    private func sendEncryptedNoisePayload(_ plaintext: Data, to peerID: PeerID) {
        let shortPeer = peerID.toShort()
        guard let recipientData = Data(hexString: shortPeer.id) else { return }
        do {
            let ciphertext = try noiseManager.encrypt(plaintext, for: shortPeer)
            let packet = BitchatPacket(
                type: MessageType.noiseEncrypted.rawValue,
                senderID: identity.peerIDData,
                recipientID: recipientData,
                timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
                payload: ciphertext,
                signature: nil,
                ttl: Self.defaultTTL,
                version: 1
            )
            transmitPacket(packet)
        } catch {
            SecureLogger.error("Clip failed to encrypt Noise payload for \(shortPeer.id.prefix(8))…: \(error)", category: .noise)
        }
    }

    // MARK: - Announce & RequestSync

    private func sendAnnounce() {
        let connectedNeighbors = knownPeersByID.values
            .filter(\.isConnected)
            .compactMap { Data(hexString: $0.peerID.id) }

        let announcement = ClipAnnouncementPacket(
            nickname: meshNickname,
            noisePublicKey: identity.noisePublicKeyData,
            signingPublicKey: identity.signingPublicKeyData,
            directNeighbors: connectedNeighbors.isEmpty ? nil : connectedNeighbors,
            capabilities: PeerCapabilities()
        )
        guard let payload = announcement.encode() else { return }
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: identity.peerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: Self.defaultTTL,
            version: 1
        )
        guard let signed = identity.signPacket(packet) else { return }
        markPacketSeen(packetDedupKey(signed))
        transmitPacket(signed)
    }

    private func sendInitialCatchUpSync(to peerID: PeerID) {
        let shortPeer = peerID.toShort()
        guard !syncedPeers.contains(shortPeer),
              let recipientData = Data(hexString: shortPeer.id) else {
            return
        }
        syncedPeers.insert(shortPeer)
        let request = RequestSyncPacket(
            p: 16,
            m: 65_536,
            data: Data(),
            types: .publicMessages
        )
        let packet = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: identity.peerIDData,
            recipientID: recipientData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: request.encode(),
            signature: nil,
            ttl: 0,
            version: 1
        )
        let finalPacket = identity.signPacket(packet) ?? packet
        transmitPacket(finalPacket)
    }

    // MARK: - Inbound Packets

    private func handleDecodedPacket(_ packet: BitchatPacket) {
        let senderPeerID = PeerID(hexData: packet.senderID)
        guard senderPeerID != identity.peerID else { return }

        let key = packetDedupKey(packet)
        if !packet.isRSR && packet.type != MessageType.fragment.rawValue {
            guard markPacketSeen(key) else { return }
        }

        switch MessageType(rawValue: packet.type) {
        case .announce:
            handleInboundAnnounce(packet, from: senderPeerID)

        case .message:
            handleInboundPublicMessage(packet, from: senderPeerID)

        case .leave:
            if var peer = knownPeersByID[senderPeerID] {
                peer.isConnected = false
                knownPeersByID[senderPeerID] = peer
                publishPeersSnapshot()
            }

        case .noiseHandshake:
            handleInboundNoiseHandshake(packet, from: senderPeerID)

        case .noiseEncrypted:
            handleInboundNoiseEncrypted(packet, from: senderPeerID)

        case .fragment:
            handleInboundFragment(packet, from: senderPeerID)

        default:
            break
        }

        // Foreground multi-hop relay for broadcast packets while Clip is open
        if !packet.isRSR,
           packet.ttl > 1,
           isBroadcastRecipient(packet.recipientID),
           packet.type == MessageType.announce.rawValue || packet.type == MessageType.message.rawValue {
            var relayed = packet
            relayed.ttl = packet.ttl - 1
            transmitPacket(relayed)
        }
    }

    private func handleInboundAnnounce(_ packet: BitchatPacket, from senderPeerID: PeerID) {
        guard let announce = ClipAnnouncementPacket.decode(from: packet.payload) else { return }
        let derivedID = PeerID(publicKey: announce.noisePublicKey)
        guard derivedID == senderPeerID else { return }
        guard identity.verifyPacketSignature(packet, publicKey: announce.signingPublicKey) else { return }

        let wasKnownConnected = knownPeersByID[senderPeerID]?.isConnected == true
        let existing = knownPeersByID[senderPeerID]
        if let existing,
           existing.signingPublicKey.count == 32,
           existing.signingPublicKey != Data(repeating: 0, count: 32),
           existing.signingPublicKey != announce.signingPublicKey {
            return
        }

        let established = noiseManager.getSession(for: senderPeerID)?.isEstablished() == true
        let updated = ClipMeshPeer(
            peerID: senderPeerID,
            nickname: announce.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "peer-\(senderPeerID.id.prefix(4))"
                : announce.nickname,
            noisePublicKey: announce.noisePublicKey,
            signingPublicKey: announce.signingPublicKey,
            nostrNpub: existing?.nostrNpub,
            isConnected: true,
            isNoiseEstablished: established,
            isVerifiedInvite: existing?.isVerifiedInvite == true,
            lastSeen: Date()
        )
        knownPeersByID[senderPeerID] = updated
        publishPeersSnapshot()

        if !wasKnownConnected {
            sendAnnounce()
            sendInitialCatchUpSync(to: senderPeerID)
        }
    }

    private func handleInboundPublicMessage(_ packet: BitchatPacket, from senderPeerID: PeerID) {
        guard isBroadcastRecipient(packet.recipientID),
              let peer = knownPeersByID[senderPeerID],
              identity.verifyPacketSignature(packet, publicKey: peer.signingPublicKey),
              let content = String(data: packet.payload, encoding: .utf8),
              !content.isEmpty else {
            return
        }

        let ts = Date(timeIntervalSince1970: Double(packet.timestamp) / 1000.0)
        if !packet.isRSR, abs(Date().timeIntervalSince(ts)) > 3600 {
            return
        }

        let msgID = MeshMessageIdentity.stableID(
            senderIDHex: senderPeerID.id,
            timestampMs: packet.timestamp,
            content: content
        )
        let msg = ClipChatMessage(
            id: msgID,
            senderPeerID: senderPeerID,
            senderNickname: peer.nickname,
            privatePeerID: nil,
            content: content,
            timestamp: ts,
            isFromSelf: false,
            isDelivered: true
        )
        let callback = onPublicMessageReceived
        Task { @MainActor in
            callback?(msg)
        }
    }

    private func handleInboundNoiseHandshake(_ packet: BitchatPacket, from senderPeerID: PeerID) {
        guard let recipientID = packet.recipientID,
              PeerID(hexData: recipientID) == identity.peerID else {
            return
        }
        do {
            let result = try noiseManager.handleIncomingHandshakeWithResult(
                from: senderPeerID,
                message: packet.payload
            )
            if let response = result.response {
                sendNoiseHandshake(response, to: senderPeerID)
            }
        } catch {
            SecureLogger.debug("Clip Noise handshake error from \(senderPeerID.id.prefix(8))…: \(error)", category: .noise)
        }
    }

    private func handleInboundNoiseEncrypted(_ packet: BitchatPacket, from senderPeerID: PeerID) {
        guard let recipientID = packet.recipientID,
              PeerID(hexData: recipientID) == identity.peerID else {
            return
        }
        do {
            let plaintext = try noiseManager.decrypt(packet.payload, from: senderPeerID)
            guard let noisePayload = NoisePayload.decode(plaintext) else { return }
            switch noisePayload.type {
            case .privateMessage:
                guard let pm = ClipPrivateMessagePacket.decode(from: noisePayload.data) else { return }
                let senderNick = knownPeersByID[senderPeerID]?.nickname ?? "peer-\(senderPeerID.id.prefix(4))"
                let ts = Date(timeIntervalSince1970: Double(packet.timestamp) / 1000.0)
                let message = ClipChatMessage(
                    id: pm.messageID,
                    senderPeerID: senderPeerID,
                    senderNickname: senderNick,
                    privatePeerID: senderPeerID,
                    content: pm.content,
                    timestamp: ts,
                    isFromSelf: false,
                    isDelivered: true
                )
                let ack = NoisePayload(type: .delivered, data: Data(pm.messageID.utf8)).encode()
                sendEncryptedNoisePayload(ack, to: senderPeerID)

                let callback = onPrivateMessageReceived
                Task { @MainActor in
                    callback?(message, senderPeerID)
                }

            case .delivered:
                if let ackedID = String(data: noisePayload.data, encoding: .utf8), !ackedID.isEmpty {
                    let callback = onPrivateMessageDelivered
                    Task { @MainActor in
                        callback?(ackedID, senderPeerID)
                    }
                }

            case .authenticatedPeerState:
                if let authState = ClipAuthenticatedPeerState.decode(from: noisePayload.data),
                   var peer = knownPeersByID[senderPeerID],
                   peer.signingPublicKey == Data(repeating: 0, count: 32) {
                    peer.signingPublicKey = authState.signingPublicKey
                    knownPeersByID[senderPeerID] = peer
                    publishPeersSnapshot()
                }

            default:
                break
            }
        } catch {
            SecureLogger.debug("Clip Noise decrypt error from \(senderPeerID.id.prefix(8))…: \(error)", category: .noise)
        }
    }

    private func handleInboundFragment(_ packet: BitchatPacket, from senderPeerID: PeerID) {
        guard let header = BLEFragmentHeader(packet: packet, rsrResponder: packet.isRSR ? senderPeerID : nil),
              header.originalType != MessageType.fragment.rawValue else {
            return
        }
        let result = fragmentBuffer.append(
            header,
            maxInFlightAssemblies: 32,
            now: Date()
        )
        if case let .complete(_, reassembledData, _) = result,
           let innerPacket = BinaryProtocol.decode(reassembledData) {
            handleDecodedPacket(innerPacket)
        }
    }

    // MARK: - Outbound Transmission

    private func transmitPacket(_ packet: BitchatPacket) {
        let shouldPad = packet.type == MessageType.noiseEncrypted.rawValue
            || packet.type == MessageType.noiseHandshake.rawValue
        guard let encoded = packet.toBinaryData(padding: shouldPad) else { return }

        bleQueue.async { [weak self] in
            guard let self else { return }
            self.sendPacketOnBLEQueue(packet, encoded: encoded)
        }
    }

    /// Runs on `bleQueue` so fragmentation respects each active peripheral's
    /// write limit and each subscribed central's negotiated notification MTU.
    private func sendPacketOnBLEQueue(_ packet: BitchatPacket, encoded: Data) {
        var activeLimits: [Int] = []
        for entry in connectedPeripherals.values where entry.peripheral.state == .connected && entry.characteristic != nil {
            let writeLimit = entry.peripheral.maximumWriteValueLength(for: .withoutResponse)
            if writeLimit > Self.fragmentFrameOverhead {
                activeLimits.append(writeLimit)
            }
        }
        for central in subscribedCentrals.values {
            let notifyLimit = central.maximumUpdateValueLength
            if notifyLimit > Self.fragmentFrameOverhead {
                activeLimits.append(notifyLimit)
            }
        }

        let effectiveLimit = min(Self.maxBLEChunkBytes, activeLimits.min() ?? Self.maxBLEChunkBytes)
        if encoded.count > effectiveLimit && packet.type != MessageType.fragment.rawValue {
            let maxPayloadChunk = max(1, effectiveLimit - Self.fragmentFrameOverhead)
            for fragFrame in makeFragmentFrames(originalPacket: packet, fullData: encoded, chunkSize: maxPayloadChunk) {
                sendRawFrameOnBLEQueue(fragFrame)
            }
            return
        }
        sendRawFrameOnBLEQueue(encoded)
    }

    private func makeFragmentFrames(originalPacket: BitchatPacket, fullData: Data, chunkSize: Int) -> [Data] {
        var fragmentIDBytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, fragmentIDBytes.count, &fragmentIDBytes)
        let fragmentID = Data(fragmentIDBytes)

        let totalChunks = (fullData.count + chunkSize - 1) / chunkSize
        guard totalChunks > 0, totalChunks <= Int(UInt16.max) else { return [] }

        var frames: [Data] = []
        frames.reserveCapacity(totalChunks)
        for index in 0..<totalChunks {
            let start = index * chunkSize
            let end = min(start + chunkSize, fullData.count)
            let chunk = fullData[start..<end]

            var payload = Data()
            payload.reserveCapacity(13 + chunk.count)
            payload.append(fragmentID)
            let idx = UInt16(index)
            payload.append(UInt8(idx >> 8))
            payload.append(UInt8(idx & 0xFF))
            let tot = UInt16(totalChunks)
            payload.append(UInt8(tot >> 8))
            payload.append(UInt8(tot & 0xFF))
            payload.append(originalPacket.type)
            payload.append(chunk)

            let fragPacket = BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: originalPacket.senderID,
                recipientID: originalPacket.recipientID,
                timestamp: originalPacket.timestamp,
                payload: payload,
                signature: nil,
                ttl: originalPacket.ttl,
                version: 1
            )
            if let encodedFrag = fragPacket.toBinaryData(padding: false) {
                frames.append(encodedFrag)
            }
        }
        return frames
    }

    private func sendRawFrameOnBLEQueue(_ data: Data) {
        for (peripheralID, entry) in connectedPeripherals {
            guard entry.peripheral.state == .connected,
                  let characteristic = entry.characteristic else {
                continue
            }
            let maxNoResp = entry.peripheral.maximumWriteValueLength(for: .withoutResponse)
            if data.count <= maxNoResp && characteristic.properties.contains(.writeWithoutResponse) {
                let hasQueuedWrites = !(pendingWritesByPeripheral[peripheralID]?.isEmpty ?? true)
                if !hasQueuedWrites && entry.peripheral.canSendWriteWithoutResponse {
                    entry.peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
                } else {
                    var queue = pendingWritesByPeripheral[peripheralID] ?? []
                    if queue.count >= Self.maxPendingWritesPerPeripheral {
                        queue.removeFirst()
                    }
                    queue.append(data)
                    pendingWritesByPeripheral[peripheralID] = queue
                }
            } else {
                entry.peripheral.writeValue(data, for: characteristic, type: .withResponse)
            }
        }

        if let pm = peripheralManager,
           pm.state == .poweredOn,
           let char = localCharacteristic,
           !subscribedCentrals.isEmpty {
            let eligibleTargets = subscribedCentrals.values.filter { $0.maximumUpdateValueLength >= data.count }
            guard !eligibleTargets.isEmpty else { return }
            if !pm.updateValue(data, for: char, onSubscribedCentrals: eligibleTargets) {
                if pendingNotifications.count >= Self.maxPendingNotifications {
                    pendingNotifications.removeFirst()
                }
                pendingNotifications.append((data: data, centrals: eligibleTargets))
            }
        }
    }

    // MARK: - Helpers

    private func publishPeersSnapshot() {
        let sorted = knownPeersByID.values.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected && !rhs.isConnected }
            if lhs.isVerifiedInvite != rhs.isVerifiedInvite { return lhs.isVerifiedInvite && !rhs.isVerifiedInvite }
            return lhs.lastSeen > rhs.lastSeen
        }
        let callback = onPeersUpdated
        Task { @MainActor in
            callback?(sorted)
        }
    }

    private func packetDedupKey(_ packet: BitchatPacket) -> String {
        let digest = SHA256.hash(data: packet.payload)
        let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(packet.type):\(packet.senderID.hexEncodedString()):\(packet.timestamp):\(prefix)"
    }

    @discardableResult
    private func markPacketSeen(_ key: String) -> Bool {
        if seenPacketIDs.contains(key) {
            return false
        }
        seenPacketIDs.insert(key)
        seenPacketOrder.append(key)
        if seenPacketOrder.count > Self.maxSeenPacketIDs {
            let evicted = seenPacketOrder.removeFirst()
            seenPacketIDs.remove(evicted)
        }
        return true
    }

    private func isBroadcastRecipient(_ recipientID: Data?) -> Bool {
        guard let recipientID, !recipientID.isEmpty else { return true }
        return recipientID.allSatisfy { $0 == 0xFF }
    }
}

extension ClipBLEMeshTransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        let callback = onBluetoothStateChanged
        Task { @MainActor in
            callback?(state)
        }
        guard state == .poweredOn else { return }

        for peripheral in central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID]) {
            discoveredPeripherals[peripheral.identifier] = peripheral
            peripheral.delegate = self
            if peripheral.state == .connected {
                connectedPeripherals[peripheral.identifier] = (peripheral, nil)
                peripheral.discoverServices([Self.serviceUUID])
            } else if connectedPeripherals.count + connectingPeripherals.count < Self.maxCentralConnections {
                connectingPeripherals.insert(peripheral.identifier)
                central.connect(peripheral, options: nil)
            }
        }

        if isForeground {
            central.scanForPeripherals(
                withServices: [Self.serviceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard isForeground else { return }
        let id = peripheral.identifier
        guard connectedPeripherals[id] == nil,
              !connectingPeripherals.contains(id),
              connectedPeripherals.count + connectingPeripherals.count < Self.maxCentralConnections else {
            return
        }
        discoveredPeripherals[id] = peripheral
        connectingPeripherals.insert(id)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        connectingPeripherals.remove(id)
        connectedPeripherals[id] = (peripheral, nil)
        notificationAssemblers[id] = NotificationStreamAssembler()
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectingPeripherals.remove(peripheral.identifier)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        connectingPeripherals.remove(id)
        connectedPeripherals.removeValue(forKey: id)
        notificationAssemblers.removeValue(forKey: id)
        pendingWritesByPeripheral.removeValue(forKey: id)
    }
}

extension ClipBLEMeshTransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let characteristics = service.characteristics else { return }
        for characteristic in characteristics where characteristic.uuid == Self.characteristicUUID {
            connectedPeripherals[peripheral.identifier] = (peripheral, characteristic)
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        meshQueue.async { [weak self] in
            self?.sendAnnounce()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let id = peripheral.identifier
        var assembler = notificationAssemblers[id] ?? NotificationStreamAssembler()
        let result = assembler.append(data)
        notificationAssemblers[id] = assembler

        for frame in result.frames {
            if let packet = BinaryProtocol.decode(frame) {
                meshQueue.async { [weak self] in
                    self?.handleDecodedPacket(packet)
                }
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        let id = peripheral.identifier
        guard let entry = connectedPeripherals[id],
              entry.peripheral.state == .connected,
              let characteristic = entry.characteristic,
              var queue = pendingWritesByPeripheral[id],
              !queue.isEmpty else {
            return
        }
        let maxNoResp = peripheral.maximumWriteValueLength(for: .withoutResponse)
        while !queue.isEmpty {
            let next = queue[0]
            if next.count <= maxNoResp && characteristic.properties.contains(.writeWithoutResponse) {
                guard peripheral.canSendWriteWithoutResponse else { break }
                queue.removeFirst()
                peripheral.writeValue(next, for: characteristic, type: .withoutResponse)
            } else {
                queue.removeFirst()
                peripheral.writeValue(next, for: characteristic, type: .withResponse)
            }
        }
        if queue.isEmpty {
            pendingWritesByPeripheral.removeValue(forKey: id)
        } else {
            pendingWritesByPeripheral[id] = queue
        }
    }
}

extension ClipBLEMeshTransport: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn else { return }
        peripheral.removeAllServices()
        let characteristic = CBMutableCharacteristic(
            type: Self.characteristicUUID,
            properties: [.notify, .write, .writeWithoutResponse, .read],
            value: nil,
            permissions: [.readable, .writeable]
        )
        localCharacteristic = characteristic
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [characteristic]
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil, isForeground else { return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        subscribedCentrals[central.identifier] = central
        meshQueue.async { [weak self] in
            self?.sendAnnounce()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentrals.removeValue(forKey: central.identifier)
        inboundWriteBuffer.remove(for: central.identifier.uuidString)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        request.value = Data()
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard !requests.isEmpty else { return }
        var chunksByCentral: [String: [BLEInboundWriteChunk]] = [:]
        for request in requests {
            if let value = request.value, !value.isEmpty {
                chunksByCentral[request.central.identifier.uuidString, default: []].append(
                    BLEInboundWriteChunk(offset: request.offset, data: value)
                )
            }
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
        let maxFrameBytes = TransportConfig.bleNotificationAssemblerHardCapBytes
        for (centralID, chunks) in chunksByCentral {
            let outcome = inboundWriteBuffer.append(
                chunks: chunks,
                for: centralID,
                capBytes: maxFrameBytes
            )
            if case let .decoded(packet, _) = outcome {
                meshQueue.async { [weak self] in
                    self?.handleDecodedPacket(packet)
                }
            }
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard let char = localCharacteristic else { return }
        while !pendingNotifications.isEmpty {
            let next = pendingNotifications[0]
            let eligible = next.centrals?.filter { $0.maximumUpdateValueLength >= next.data.count }
            if let eligible, eligible.isEmpty {
                pendingNotifications.removeFirst()
                continue
            }
            if peripheral.updateValue(next.data, for: char, onSubscribedCentrals: eligible) {
                pendingNotifications.removeFirst()
            } else {
                break
            }
        }
    }
}

// MARK: - MainActor Observable Engine

@Observable
@MainActor
final class ClipBLEMeshEngine {
    private(set) var isStarted = false
    private(set) var bluetoothState: CBManagerState = .unknown
    private(set) var peers: [ClipMeshPeer] = []
    private(set) var publicMessages: [ClipChatMessage] = []
    private(set) var privateMessagesByPeer: [PeerID: [ClipChatMessage]] = [:]
    private(set) var unreadCountByPeer: [PeerID: Int] = [:]
    var nickname: String
    var invocationContext: ClipInvocationContext = .nearby(inviterHint: nil)
    var activePrivatePeerID: PeerID? {
        didSet {
            if let peer = activePrivatePeerID {
                unreadCountByPeer[peer] = 0
            }
            scheduleHandoffStage()
        }
    }

    let identity: ClipIdentityStore
    @ObservationIgnored private let transport: ClipBLEMeshTransport
    @ObservationIgnored private var handoffStageTask: Task<Void, Never>?

    private static let maxPublicMessages = 200
    private static let maxPrivateMessagesPerPeer = 150

    var myPeerID: PeerID { identity.peerID }
    var connectedPeerCount: Int { peers.filter(\.isConnected).count }

    var highlightedInviterPeer: ClipMeshPeer? {
        guard let target = invocationContext.targetShortPeerID else { return nil }
        return peers.first(where: { $0.peerID == target })
    }

    init(identity: ClipIdentityStore = ClipIdentityStore()) {
        self.identity = identity
        let initialNick = identity.defaultNickname()
        self.nickname = initialNick
        self.transport = ClipBLEMeshTransport(identity: identity, initialNickname: initialNick)

        transport.onBluetoothStateChanged = { [weak self] state in
            self?.bluetoothState = state
        }
        transport.onPeersUpdated = { [weak self] peers in
            self?.peers = peers
            self?.scheduleHandoffStage()
        }
        transport.onPublicMessageReceived = { [weak self] msg in
            self?.appendPublicMessage(msg)
        }
        transport.onPrivateMessageReceived = { [weak self] msg, peerID in
            self?.appendPrivateMessage(msg, for: peerID)
        }
        transport.onPrivateMessageDelivered = { [weak self] messageID, peerID in
            self?.markPrivateMessageDelivered(messageID: messageID, from: peerID)
        }
    }

    func applyInvocation(_ context: ClipInvocationContext) {
        invocationContext = context
        switch context {
        case .nearby:
            break
        case .verifiedFriend(let verified), .verifiedCrew(let verified):
            transport.seedVerifiedPeer(verified)
        }
    }

    func start(withNickname chosenNickname: String) {
        let trimmed = chosenNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNick = trimmed.isEmpty
            ? identity.defaultNickname()
            : String(trimmed.prefix(AppClipHandoffPayload.maxNicknameLength))
        nickname = finalNick
        identity.saveNickname(finalNick)
        isStarted = true
        transport.start(nickname: finalNick)
        scheduleHandoffStage()
    }

    func updateNickname(_ newNickname: String) {
        let trimmed = newNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cleaned = String(trimmed.prefix(AppClipHandoffPayload.maxNicknameLength))
        nickname = cleaned
        identity.saveNickname(cleaned)
        transport.updateNickname(cleaned)
        scheduleHandoffStage()
    }

    func handleScenePhase(isActive: Bool) {
        transport.setForeground(isActive)
        if !isActive {
            stageHandoffNow()
        }
    }

    func sendPublicMessage(_ rawText: String) {
        let content = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        let now = Date()
        let msgID = MeshMessageIdentity.stableID(
            senderIDHex: identity.peerID.id,
            timestampMs: UInt64(now.timeIntervalSince1970 * 1000),
            content: content
        )
        let localMessage = ClipChatMessage(
            id: msgID,
            senderPeerID: identity.peerID,
            senderNickname: nickname,
            privatePeerID: nil,
            content: content,
            timestamp: now,
            isFromSelf: true,
            isDelivered: true
        )
        appendPublicMessage(localMessage)
        transport.sendPublicMessage(content: content, timestamp: now)
    }

    func sendPrivateMessage(_ rawText: String, to peerID: PeerID) {
        let content = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        let shortPeer = peerID.toShort()
        let messageID = UUID().uuidString
        let localMessage = ClipChatMessage(
            id: messageID,
            senderPeerID: identity.peerID,
            senderNickname: nickname,
            privatePeerID: shortPeer,
            content: content,
            timestamp: Date(),
            isFromSelf: true,
            isDelivered: false
        )
        appendPrivateMessage(localMessage, for: shortPeer)
        transport.sendPrivateMessage(id: messageID, content: content, to: shortPeer)
    }

    func togglePublicReaction(_ emoji: String, on messageID: String) {
        sendPublicMessage(ClipMessageInteractions.encodeReaction(emoji: emoji, toMessageID: messageID))
    }

    func togglePrivateReaction(_ emoji: String, on messageID: String, with peerID: PeerID) {
        sendPrivateMessage(ClipMessageInteractions.encodeReaction(emoji: emoji, toMessageID: messageID), to: peerID)
    }

    func ensureNoiseHandshake(with peerID: PeerID) {
        transport.ensureNoiseHandshake(with: peerID)
    }

    func stageHandoffNow() {
        handoffStageTask?.cancel()
        handoffStageTask = nil

        let handoffPeers: [AppClipHandoffPeer] = peers.map { peer in
            AppClipHandoffPeer(
                noisePublicKey: peer.noisePublicKey,
                signingPublicKey: peer.signingPublicKey,
                nickname: peer.nickname,
                nostrNpub: peer.nostrNpub,
                isVerified: peer.isVerifiedInvite
            )
        }

        var combinedMessages: [AppClipHandoffMessage] = publicMessages.map { msg in
            AppClipHandoffMessage(
                id: msg.id,
                senderNickname: msg.senderNickname,
                senderPeerIDHex: msg.senderPeerID.id,
                recipientPeerIDHex: nil,
                content: msg.content,
                timestamp: msg.timestamp,
                isFromSelf: msg.isFromSelf,
                isDelivered: msg.isDelivered
            )
        }
        for (peerID, thread) in privateMessagesByPeer {
            for msg in thread {
                combinedMessages.append(
                    AppClipHandoffMessage(
                        id: msg.id,
                        senderNickname: msg.senderNickname,
                        senderPeerIDHex: msg.senderPeerID.id,
                        recipientPeerIDHex: peerID.id,
                        content: msg.content,
                        timestamp: msg.timestamp,
                        isFromSelf: msg.isFromSelf,
                        isDelivered: msg.isDelivered
                    )
                )
            }
        }
        combinedMessages.sort { $0.timestamp < $1.timestamp }

        identity.stageHandoff(
            nickname: nickname,
            peers: handoffPeers,
            messages: combinedMessages,
            lastActivePeerIDHex: activePrivatePeerID?.id
        )
    }

    private func scheduleHandoffStage() {
        handoffStageTask?.cancel()
        handoffStageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.stageHandoffNow()
        }
    }

    private func appendPublicMessage(_ message: ClipChatMessage) {
        guard !publicMessages.contains(where: { $0.id == message.id }) else { return }
        publicMessages.append(message)
        publicMessages.sort { $0.timestamp < $1.timestamp }
        if publicMessages.count > Self.maxPublicMessages {
            publicMessages.removeFirst(publicMessages.count - Self.maxPublicMessages)
        }
        scheduleHandoffStage()
    }

    private func appendPrivateMessage(_ message: ClipChatMessage, for peerID: PeerID) {
        var thread = privateMessagesByPeer[peerID] ?? []
        guard !thread.contains(where: { $0.id == message.id }) else { return }
        thread.append(message)
        thread.sort { $0.timestamp < $1.timestamp }
        if thread.count > Self.maxPrivateMessagesPerPeer {
            thread.removeFirst(thread.count - Self.maxPrivateMessagesPerPeer)
        }
        privateMessagesByPeer[peerID] = thread
        if !message.isFromSelf,
           activePrivatePeerID != peerID,
           ClipMessageInteractions.parseReaction(from: message.content) == nil {
            unreadCountByPeer[peerID, default: 0] += 1
        }
        scheduleHandoffStage()
    }

    private func markPrivateMessageDelivered(messageID: String, from peerID: PeerID) {
        guard var thread = privateMessagesByPeer[peerID],
              let idx = thread.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        thread[idx].isDelivered = true
        privateMessagesByPeer[peerID] = thread
        scheduleHandoffStage()
    }
}
