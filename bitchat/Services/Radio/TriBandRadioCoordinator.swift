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
import Combine
import Foundation

struct TriBandPeerCapabilitiesSummary: Equatable, Sendable {
    let uwbPeers: [PeerID]
    let wifiBulkPeers: [PeerID]
    let loraBridgePeers: [PeerID]
}

@MainActor
final class TriBandRadioCoordinator: ObservableObject {
    static let shared = TriBandRadioCoordinator()

    let uwbService: UWBRangingService
    let wifiBulkService: WiFiBulkTransferService
    let loraBridgeService: LoRaBridgeService

    private weak var transport: (any MeshTriBandTransporting)?
    private nonisolated(unsafe) var privacyObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var onPeerVerifiedByUWB: (@MainActor (_ peerID: PeerID) -> Void)?
    private var resolveFingerprintForPeer: (@MainActor (_ peerID: PeerID) -> String?)?
    private var resolveCrewGroupMembershipToken: (@MainActor (_ groupID: Data) -> UUID?)?
    /// Per-membership RAM-only tokens for groups where this device explicitly
    /// opened Crew Radar UWB ranging during the current session (pruned on
    /// group teardown, cleared when UWB is disabled/stealth or on panic wipe).
    private var initiatedCrewGroupTokens: [Data: UUID] = [:]

    init(
        uwbService: UWBRangingService = .shared,
        wifiBulkService: WiFiBulkTransferService = .shared,
        loraBridgeService: LoRaBridgeService = .shared
    ) {
        self.uwbService = uwbService
        self.wifiBulkService = wifiBulkService
        self.loraBridgeService = loraBridgeService

        // Re-publish objectWillChange whenever any child radio service updates
        // so SwiftUI views observing the coordinator stay live.
        uwbService.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        wifiBulkService.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        loraBridgeService.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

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
        hasEstablishedNoiseSession: @escaping @MainActor (PeerID) -> Bool,
        peerFingerprint: @escaping @MainActor (PeerID) -> String?,
        onPeerVerifiedByUWB: @escaping @MainActor (PeerID) -> Void,
        groupMembershipToken: (@MainActor (_ groupID: Data) -> UUID?)? = nil,
        isCrewGroupMember: (@MainActor (_ peerID: PeerID, _ groupID: Data, _ initiatedMembershipToken: UUID?) -> Bool)? = nil
    ) {
        self.transport = transport
        self.resolveFingerprintForPeer = peerFingerprint
        self.onPeerVerifiedByUWB = onPeerVerifiedByUWB
        self.resolveCrewGroupMembershipToken = groupMembershipToken
        self.initiatedCrewGroupTokens.removeAll()

        // Band 1: UWB
        uwbService.sendHandshakePayload = { [weak transport] payload, peerID in
            transport?.sendUWBHandshake(payload, to: peerID)
        }
        uwbService.localFingerprintProvider = localFingerprint
        uwbService.peerFingerprintProvider = peerFingerprint
        uwbService.hasEstablishedNoiseSession = hasEstablishedNoiseSession
        uwbService.peerSupportsUWB = { [weak transport] peerID in
            transport?.peerAdvertisesCapability(.uwbRanging, peerID: peerID) ?? false
        }
        uwbService.isAuthorizedCrewRangingPeer = { [weak self] peerID, groupID in
            guard let self else { return false }
            return isCrewGroupMember?(peerID, groupID, self.initiatedCrewGroupTokens[groupID]) ?? false
        }
        uwbService.isPeerBlocked = isPeerBlocked
        uwbService.onAvailabilityChanged = { [weak self] _ in
            self?.syncAdvertisedCapabilities()
        }
        uwbService.onRangingSampleUpdated = { [weak self] sample in
            guard let self,
                  let fingerprint = self.resolveFingerprintForPeer?(sample.peerID) else {
                return
            }
            CrewRadarStore.shared.recordUWBSample(sample, forFingerprint: fingerprint)
        }

        // Band 2: P2P Wi-Fi Bulk
        wifiBulkService.sendOfferPayload = { [weak transport] payload, peerID in
            transport?.sendWiFiBulkOffer(payload, to: peerID)
        }
        wifiBulkService.sendAcceptPayload = { [weak transport] payload, peerID in
            transport?.sendWiFiBulkAccept(payload, to: peerID)
        }
        wifiBulkService.isPeerBlocked = isPeerBlocked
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

        // Band 3: LoRa Bridge
        loraBridgeService.onInboundMeshPacket = { [weak transport] packet in
            transport?.injectExternalMeshPacket(packet)
        }
        loraBridgeService.onAvailabilityChanged = { [weak self] _ in
            self?.syncAdvertisedCapabilities()
        }
        transport.onOutboundMeshPacketForBridge = { [weak self] packet in
            self?.loraBridgeService.enqueueForLoRaBridge(packet)
        }

        refreshForPrivacyMode()
    }

    // MARK: - Capability Synchronization

    func refreshForPrivacyMode() {
        uwbService.refreshForPrivacyMode()
        wifiBulkService.refreshForPrivacyMode()
        syncAdvertisedCapabilities()
    }

    func syncAdvertisedCapabilities() {
        var next: PeerCapabilities = []
        if uwbService.shouldAdvertiseCapability {
            next.insert(.uwbRanging)
        } else {
            initiatedCrewGroupTokens.removeAll()
        }
        if wifiBulkService.shouldAdvertiseCapability {
            next.insert(.wifiBulk)
        }
        if loraBridgeService.shouldAdvertiseCapability {
            next.insert(.loraBridge)
        }
        transport?.setLocalCapability(.uwbRanging, enabled: next.contains(.uwbRanging))
        transport?.setLocalCapability(.wifiBulk, enabled: next.contains(.wifiBulk))
        transport?.setLocalCapability(.loraBridge, enabled: next.contains(.loraBridge))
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

    /// Drops remembered Crew Radar consent for any group that is no longer
    /// active in `GroupStore` (e.g. after leaving or being removed).
    func pruneInitiatedCrewGroups(activeGroupIDs: Set<Data>) {
        initiatedCrewGroupTokens = initiatedCrewGroupTokens.filter { activeGroupIDs.contains($0.key) }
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
        if let resolveToken = resolveCrewGroupMembershipToken {
            guard let membershipToken = resolveToken(group.groupID) else {
                return 0
            }
            initiatedCrewGroupTokens[group.groupID] = membershipToken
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
        onPeerVerifiedByUWB?(confirmed.peerID)
        return true
    }

    // MARK: - Panic Wipe

    func resetForPanic() {
        initiatedCrewGroupTokens.removeAll()
        uwbService.resetForPanic()
        wifiBulkService.resetForPanic()
        loraBridgeService.resetForPanic()
        CrewRadarStore.shared.clearUWBSamples()
        TriBandRadioSettings.resetForPanic()
        transport?.setLocalCapability(.uwbRanging, enabled: false)
        transport?.setLocalCapability(.wifiBulk, enabled: false)
        transport?.setLocalCapability(.loraBridge, enabled: false)
    }
}
