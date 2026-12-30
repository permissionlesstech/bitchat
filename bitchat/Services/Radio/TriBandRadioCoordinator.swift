//
// TriBandRadioCoordinator.swift
// bitchat
//
// Unified orchestrator for the Tri-Band Radio Fabric sitting alongside BLE:
// - Band 1: Ultra Wideband (`UWBRangingService`) — centimeter Crew Radar &
//           speed-of-light physical proximity verification.
// - Band 2: P2P Wi-Fi (`WiFiBulkTransferService`) — high-speed AEAD local media
//           bursts with seamless BLE fallback.
// - Band 3: LoRa Bridge (`LoRaBridgeService`) — BLE-paired Meshtastic / RNode
//           KISS long-range off-grid packet bridge.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation
import Observation

struct TriBandPeerCapabilitiesSummary: Equatable, Sendable {
    let uwbPeers: [PeerID]
    let wifiBulkPeers: [PeerID]
    let loraBridgePeers: [PeerID]
}

@Observable
@MainActor
final class TriBandRadioCoordinator {
    static let shared = TriBandRadioCoordinator()

    @ObservationIgnored let uwbService: UWBRangingService
    @ObservationIgnored let wifiBulkService: WiFiBulkTransferService
    @ObservationIgnored let loraBridgeService: LoRaBridgeService
    private(set) var advertisedCapabilities: PeerCapabilities = []
    @ObservationIgnored private let crewRadarStore: CrewRadarStore

    @ObservationIgnored private weak var transport: (any MeshTriBandTransporting)?
    @ObservationIgnored private nonisolated(unsafe) var privacyObserver: NSObjectProtocol?
    @ObservationIgnored private var observations = Set<ObservationToken>()
    @ObservationIgnored private var onPeerVerifiedByUWB: (@MainActor (_ peerID: PeerID, _ confirmedFingerprint: String) -> Bool)?
    @ObservationIgnored private var resolveFingerprintForPeer: (@MainActor (_ peerID: PeerID) -> String?)?

    init(
        uwbService: UWBRangingService = .shared,
        wifiBulkService: WiFiBulkTransferService = .shared,
        loraBridgeService: LoRaBridgeService = .shared,
        crewRadarStore: CrewRadarStore = .shared
    ) {
        self.uwbService = uwbService
        self.wifiBulkService = wifiBulkService
        self.loraBridgeService = loraBridgeService
        self.crewRadarStore = crewRadarStore

        // Observe only coarse capability-affecting state transitions rather than
        // 60–360 Hz UWB ranging samples or Wi-Fi transfer progress ticks, so
        // views like AppInfoView do not redraw continuously.
        ObservationToken.observe({ [weak self] in
            guard let self else { return }
            _ = self.uwbService.isEnabled
            _ = self.wifiBulkService.isEnabled
            _ = self.loraBridgeService.isEnabled
            _ = self.loraBridgeService.connectionState
        }) { [weak self] in
            self?.syncAdvertisedCapabilities()
        }
        .store(in: &observations)
        syncAdvertisedCapabilities()

        privacyObserver = NotificationCenter.default.addObserver(
            forName: PrivacyModeSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshForPrivacyMode()
            }
        }
    }

    deinit {
        if let privacyObserver {
            NotificationCenter.default.removeObserver(privacyObserver)
        }
    }

    // MARK: - Wiring

    func configure(
        transport: any MeshTriBandTransporting,
        localFingerprint: @escaping @MainActor () -> String?,
        isPeerBlocked: @escaping @MainActor (PeerID) -> Bool,
        isPeerAuthorizedForCrewRanging: @escaping @MainActor (PeerID, Data) -> Bool = { _, _ in false },
        isPeerAuthorizedForWiFiBulk: @escaping @MainActor (PeerID) -> Bool = { _ in false },
        hasEstablishedNoiseSession: @escaping @MainActor (PeerID) -> Bool,
        peerFingerprint: @escaping @MainActor (PeerID) -> String?,
        onPeerVerifiedByUWB: @escaping @MainActor (PeerID, String) -> Bool,
        onBlockedOutboundTransferCancelled: (@MainActor (String) -> Void)? = nil
    ) {
        self.transport = transport
        self.resolveFingerprintForPeer = peerFingerprint
        self.onPeerVerifiedByUWB = onPeerVerifiedByUWB

        // Band 1: UWB
        uwbService.sendHandshakePayload = { [weak transport] payload, peerID in
            transport?.sendUWBHandshake(payload, to: peerID)
        }
        uwbService.localFingerprintProvider = localFingerprint
        uwbService.peerFingerprintProvider = peerFingerprint
        uwbService.hasEstablishedNoiseSession = hasEstablishedNoiseSession
        uwbService.isPeerBlocked = isPeerBlocked
        uwbService.isPeerAuthorizedForCrewRanging = isPeerAuthorizedForCrewRanging
        uwbService.onAvailabilityChanged = { [weak self] _ in
            self?.syncAdvertisedCapabilities()
        }
        uwbService.onRangingSampleUpdated = { [weak self] sample in
            guard let self,
                  let fingerprint = self.resolveFingerprintForPeer?(sample.peerID) else {
                return
            }
            self.crewRadarStore.recordUWBSample(sample, forFingerprint: fingerprint)
        }

        // Band 2: P2P Wi-Fi Bulk
        wifiBulkService.sendOfferPayload = { [weak transport] payload, peerID in
            transport?.sendWiFiBulkOffer(payload, to: peerID)
        }
        wifiBulkService.sendAcceptPayload = { [weak transport] payload, peerID in
            transport?.sendWiFiBulkAccept(payload, to: peerID)
        }
        wifiBulkService.isPeerBlocked = isPeerBlocked
        wifiBulkService.isPeerAuthorizedForAutoAccept = isPeerAuthorizedForWiFiBulk
        wifiBulkService.hasEstablishedNoiseSession = hasEstablishedNoiseSession
        wifiBulkService.peerSupportsWiFiBulk = { [weak transport] peerID in
            transport?.peerAdvertisesCapability(.wifiBulk, peerID: peerID) ?? false
        }
        wifiBulkService.onAvailabilityChanged = { [weak self] _ in
            self?.syncAdvertisedCapabilities()
        }
        wifiBulkService.onReceivedPrivateFile = { [weak transport] filePacket, peerID, transferID in
            transport?.deliverExternalPrivateFile(filePacket, from: peerID, transferID: transferID)
        }
        wifiBulkService.onBlockedOutboundTransferCancelled = onBlockedOutboundTransferCancelled

        // Band 3: LoRa Bridge
        loraBridgeService.onInboundMeshPacket = { [weak transport] packet in
            transport?.injectExternalMeshPacket(packet)
        }
        loraBridgeService.onAvailabilityChanged = { [weak self] _ in
            self?.syncAdvertisedCapabilities()
        }

        refreshForPrivacyMode()
    }

    // MARK: - Capability Synchronization

    func refreshForPrivacyMode() {
        uwbService.refreshForPrivacyMode()
        wifiBulkService.refreshForPrivacyMode()
        loraBridgeService.refreshForPrivacyMode()
        syncAdvertisedCapabilities()
    }

    func syncAdvertisedCapabilities() {
        var next: PeerCapabilities = []
        if uwbService.shouldAdvertiseCapability {
            next.insert(.uwbRanging)
        }
        if wifiBulkService.shouldAdvertiseCapability {
            next.insert(.wifiBulk)
        }
        if loraBridgeService.shouldAdvertiseCapability {
            next.insert(.loraBridge)
        }
        if advertisedCapabilities != next {
            advertisedCapabilities = next
        }
        let loraActive = next.contains(.loraBridge)
        transport?.setLocalCapability(.uwbRanging, enabled: next.contains(.uwbRanging))
        transport?.setLocalCapability(.wifiBulk, enabled: next.contains(.wifiBulk))
        transport?.setLocalCapability(.loraBridge, enabled: loraActive)
        // Only install the outbound LoRa forwarding sink when the bridge is
        // actually enabled and connected, avoiding unnecessary BLE encode +
        // MainActor hop overhead on 100% of mesh packets when LoRa is idle.
        if loraActive {
            transport?.onOutboundMeshPacketForBridge = { [weak self] packet in
                self?.loraBridgeService.enqueueForLoRaBridge(packet)
            }
        } else {
            transport?.onOutboundMeshPacketForBridge = nil
        }
    }

    func reachableCapabilityPeers() -> TriBandPeerCapabilitiesSummary {
        guard let transport else {
            return TriBandPeerCapabilitiesSummary(uwbPeers: [], wifiBulkPeers: [], loraBridgePeers: [])
        }
        return TriBandPeerCapabilitiesSummary(
            uwbPeers: transport.reachablePeers(advertising: .uwbRanging),
            wifiBulkPeers: transport.reachablePeers(advertising: .wifiBulk),
            loraBridgePeers: transport.reachablePeers(advertising: .loraBridge)
        )
    }

    func peerAdvertises(_ capability: PeerCapabilities, peerID: PeerID) -> Bool {
        transport?.peerAdvertisesCapability(capability, peerID: peerID) ?? false
    }

    // MARK: - Inbound Noise Payload Routing

    func handleUWBHandshakePayload(_ payload: Data, from peerID: PeerID) {
        uwbService.handleInboundHandshakePayload(payload, from: peerID)
    }

    func handleWiFiBulkOfferPayload(_ payload: Data, from peerID: PeerID) {
        wifiBulkService.handleInboundOfferPayload(payload, from: peerID)
    }

    func handleWiFiBulkAcceptPayload(_ payload: Data, from peerID: PeerID) {
        wifiBulkService.handleInboundAcceptPayload(payload, from: peerID)
    }

    func handlePeerDisconnected(_ peerID: PeerID) {
        uwbService.handlePeerDisconnected(peerID)
        wifiBulkService.handlePeerDisconnected(peerID)
    }

    @discardableResult
    func handlePeerBlocked(_ peerID: PeerID, fingerprint resolvedFingerprint: String? = nil) -> [String] {
        let shortPeer = peerID.toShort()
        transport?.cancelPendingTriBandPayloads(for: shortPeer)
        uwbService.handlePeerBlocked(shortPeer)
        let cancelledWiFiTransferIDs = wifiBulkService.handlePeerBlocked(shortPeer)
        let fingerprint = resolvedFingerprint
            ?? resolveFingerprintForPeer?(peerID)
            ?? (shortPeer != peerID ? resolveFingerprintForPeer?(shortPeer) : nil)
            ?? peerID.noiseKey?.sha256Fingerprint()
        crewRadarStore.removeUWBSample(forFingerprint: fingerprint, peerID: shortPeer)
        if let fingerprint {
            crewRadarStore.removePins(forFingerprint: fingerprint)
        }
        return cancelledWiFiTransferIDs
    }

    /// Stops a live Crew Radar UWB session for `fingerprint` without treating
    /// the peer as blocked. Used when a member leaves their last shared crew.
    func stopCrewRadarRanging(forFingerprint fingerprint: String) {
        for peerID in uwbService.activeSessionPeers {
            let resolved = resolveFingerprintForPeer?(peerID)
                ?? peerID.noiseKey?.sha256Fingerprint()
            guard resolved == fingerprint else { continue }
            uwbService.stopCrewRadarSession(for: peerID)
        }
    }

    // MARK: - High-Level Actions

    /// Starts UWB centimeter ranging with all currently reachable group members
    /// who advertise `.uwbRanging` and hold an established Noise session.
    @discardableResult
    func startCrewUWBRanging(for group: BitchatGroup) -> Int {
        guard uwbService.shouldAdvertiseCapability,
              let resolveFP = resolveFingerprintForPeer else {
            return 0
        }
        let memberFingerprints = Set(group.members.map(\.fingerprint))
        var startedCount = 0
        for peerID in reachableCapabilityPeers().uwbPeers {
            guard peerAdvertises(.uwbRanging, peerID: peerID),
                  let fp = resolveFP(peerID),
                  memberFingerprints.contains(fp) else {
                continue
            }
            if uwbService.startCrewRanging(with: peerID, groupID: group.groupID) {
                startedCount += 1
            }
        }
        return startedCount
    }

    /// Commits a converged speed-of-light UWB proximity verification ONLY after
    /// the user confirms the Noise-bound 6-digit SAS code matches on both phones.
    @discardableResult
    func confirmUWBProximityVerification(confirmedSASCode: String) -> Bool {
        guard let confirmed = uwbService.consumeConfirmedProximityVerification(confirmedSASCode: confirmedSASCode) else {
            return false
        }
        guard let onPeerVerifiedByUWB else {
            return true
        }
        return onPeerVerifiedByUWB(confirmed.peerID, confirmed.fingerprint)
    }

    // MARK: - Identity Replacement & Panic Wipe

    /// Tears down active UWB/Wi-Fi sessions and clears queued LoRa traffic from
    /// a replaced identity while keeping user radio preferences intact.
    func resetForIdentityChange() {
        uwbService.resetForIdentityChange()
        wifiBulkService.resetForIdentityChange()
        loraBridgeService.resetForIdentityChange()
        CrewRadarStore.shared.clearUWBSamples()
        syncAdvertisedCapabilities()
    }

    func resetForPanic() {
        uwbService.resetForPanic()
        wifiBulkService.resetForPanic()
        loraBridgeService.resetForPanic()
        crewRadarStore.clearUWBSamples()
        TriBandRadioSettings.resetForPanic()
        transport?.setLocalCapability(.uwbRanging, enabled: false)
        transport?.setLocalCapability(.wifiBulk, enabled: false)
        transport?.setLocalCapability(.loraBridge, enabled: false)
        transport?.onOutboundMeshPacketForBridge = nil
        if !advertisedCapabilities.isEmpty {
            advertisedCapabilities = []
        }
    }
}
