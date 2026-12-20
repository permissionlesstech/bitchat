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

extension BLEService {
    func peerAdvertisesCapability(_ capability: PeerCapabilities, peerID: PeerID) -> Bool {
        let shortPeer = peerID.toShort()
        let registryCapability = peerRegistry.read { registry -> Bool? in
            registry.info(for: shortPeer)?.capabilities.contains(capability)
        }
        if let registryCapability {
            return registryCapability
        }
        let currentGen = noiseService.sessionGeneration(for: shortPeer)
        let sessionInputs = privateMediaSessions.policyInputs(for: shortPeer)
        if let currentGen,
           sessionInputs.sessionGeneration == currentGen,
           let authenticated = sessionInputs.authenticatedState,
           authenticated.sessionGeneration == currentGen {
            return authenticated.capabilities.contains(capability)
        }
        return false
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
        if let staticKey = noiseService.getPeerPublicKeyData(shortPeer)
            ?? peerRegistry.read({ $0.info(for: shortPeer)?.noisePublicKey }),
           identityManager.isBlocked(fingerprint: staticKey.sha256Fingerprint()) {
            return true
        }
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
