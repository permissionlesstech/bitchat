//
// BLEService+TriBandRadio.swift
// bitchat
//
// Implements `MeshTriBandTransporting` on `BLEService` so Band 1 (UWB),
// Band 2 (P2P Wi-Fi bulk bursts), and Band 3 (LoRa long-range bridge) ride
// cleanly on top of the BLE mesh's Noise sessions, capability announces,
// private media pipeline, and deduplicated packet ingress.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation

extension BLEMeshEngine {
    func peerAdvertisesCapability(_ capability: PeerCapabilities, peerID: PeerID) -> Bool {
        let shortPeer = peerID.toShort()
        return peerRegistry.read { registry in
            registry.info(for: shortPeer)?.capabilities.contains(capability) ?? false
        }
    }

    func reachablePeers(advertising capability: PeerCapabilities) -> [PeerID] {
        peerRegistry.reachablePeers(advertising: capability, now: Date())
    }

    // MARK: - Authenticated Noise Control Plane (0x23 / 0x24 / 0x25)

    func sendUWBHandshake(_ payload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .uwbHandshake, data: payload).encode(), to: peerID)
    }

    func sendWiFiBulkOffer(_ payload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .wifiBulkOffer, data: payload).encode(), to: peerID)
    }

    func sendWiFiBulkAccept(_ payload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .wifiBulkAccept, data: payload).encode(), to: peerID)
    }

    func cancelPendingTriBandPayloads(for peerID: PeerID) {
        let shortPeer = peerID.toShort()
        messageQueue.async { [weak self] in
            self?.pendingNoiseSessionQueues.removeTriBandPayloads(for: shortPeer)
        }
    }

    func isMeshPeerBlocked(_ peerID: PeerID) -> Bool {
        let shortPeer = peerID.toShort()
        if let staticKey = noiseService.getPeerPublicKeyData(shortPeer),
           identityManager.isBlocked(fingerprint: staticKey.sha256Fingerprint()) {
            return true
        }
        return isMeshPeerBlockedWithoutSession(shortPeer)
    }

    /// The blocks that need no Noise session: the key the peer announced, and
    /// each stored identity with its peer ID. It reads the peer registry and
    /// the identity store only, so `bleQueue` can ask it without a wait for
    /// the engine or for the Noise service.
    func isMeshPeerBlockedWithoutSession(_ shortPeer: PeerID) -> Bool {
        if let fingerprint = peerRegistry.fingerprint(for: shortPeer),
           identityManager.isBlocked(fingerprint: fingerprint) {
            return true
        }
        return identityManager.getCryptoIdentitiesByPeerIDPrefix(shortPeer)
            .contains { identityManager.isBlocked(fingerprint: $0.fingerprint) }
    }

    // MARK: - Band 2: P2P Wi-Fi Verified Private Media Delivery

    func deliverExternalPrivateFile(
        _ filePacket: BitchatFilePacket,
        from peerID: PeerID,
        transferID: String
    ) {
        guard !isPanicSuspended,
              let encoded = filePacket.encode() else {
            return
        }
        let timestamp = Date()
        messageQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            self.fileTransferHandler.handlePrivatePayload(
                encoded,
                from: peerID.toShort(),
                timestamp: timestamp
            )
            SecureLogger.debug(
                "📶 WiFiBulk delivered verified private media \(transferID.prefix(8))… from \(peerID.id.prefix(8))…",
                category: .ble
            )
        }
    }

    // MARK: - Band 3: LoRa Inbound Packet Injection

    func injectExternalMeshPacket(_ packet: BitchatPacket) {
        guard !isPanicSuspended else { return }
        let senderPeer = PeerID(hexData: packet.senderID)
        // Enforce core ingress invariants on LoRa-bridged packets:
        // reject self-loopback, unsolicited sync-response (isRSR) flags,
        // and excessive future timestamp skew.
        guard senderPeer != myPeerID else {
            SecureLogger.debug("LoRa: dropped self-loopback packet", category: .ble)
            return
        }
        guard !packet.isRSR else {
            SecureLogger.warning("LoRa: dropped unsolicited isRSR packet from \(senderPeer.id.prefix(8))…", category: .security)
            return
        }
        let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        if packet.timestamp > nowMs, packet.timestamp - nowMs > TransportConfig.bleMaxTimestampSkewMs {
            SecureLogger.warning("LoRa: dropped packet with excessive future timestamp skew from \(senderPeer.id.prefix(8))…", category: .security)
            return
        }
        handleReceivedPacket(packet, from: senderPeer)
    }

    /// Forwards eligible outbound mesh packets to an attached LoRa bridge
    /// without blocking the BLE engine queue.
    func forwardPacketToLoRaBridgeIfEligible(_ packet: BitchatPacket) {
        guard let sink = onOutboundMeshPacketForBridge else { return }
        guard LoRaRelayPolicy.admissionPriority(for: packet) != nil else { return }
        notifyUI {
            sink(packet)
        }
    }
}
