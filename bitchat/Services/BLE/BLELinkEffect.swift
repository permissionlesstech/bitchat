//
// BLELinkEffect.swift
// bitchat
//
// Typed physical link-layer commands (engine → BLELinkLayer) and upward host
// callbacks (BLELinkLayer → engine/service). See docs/BLE-ARCHITECTURE-V3.md.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
@preconcurrency import CoreBluetooth
import Foundation

/// Downward physical commands issued by the mesh engine and executed on
/// `BLELinkLayer`'s dedicated `bleQueue`. CoreBluetooth handles and physical
/// write/notification buffers never leak outside `BLELinkLayer`.
enum BLELinkEffect: @unchecked Sendable {
    case writePeripheral(
        data: Data,
        peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        priority: BLEOutboundWritePriority
    )
    case notifyCentrals(
        data: Data,
        centrals: [CBCentral],
        characteristic: CBMutableCharacteristic,
        context: String
    )
    case beginFragmentScanPause(token: UUID, duration: TimeInterval)
    case endFragmentScanPause(token: UUID)
    case retireRedundantPeripheral(uuid: String)
    #if os(iOS)
    case performBackgroundWakeMaintenanceIfStale
    #endif
}

/// Upward port from `BLELinkLayer` (`bleQueue`) to the engine/service host.
///
/// Concurrency contract: methods here may be invoked from `bleQueue`.
/// Implementations must NEVER synchronously block back on the engine queue
/// (see `BLEQueueContractTests` and `docs/BLE-ARCHITECTURE-V3.md`).
protocol BLELinkLayerDelegate: AnyObject {
    func linkLayer(_ linkLayer: BLELinkLayer, didEmit event: BLELinkEvent)
    func linkLayer(_ linkLayer: BLELinkLayer, didUpdateBluetoothState state: CBManagerState)
    func linkLayer(
        _ linkLayer: BLELinkLayer,
        didBecomeReadyForPostSubscribeAnnounce sendAnnounce: Bool,
        afterDelay delay: TimeInterval?
    )
    func linkLayer(
        _ linkLayer: BLELinkLayer,
        didRunMaintenance plan: BLEMaintenancePlan,
        hasActiveLinks: Bool,
        hasNoPeers: Bool,
        now: Date
    )
    func linkLayerDidRequestConnectivityCheck(_ linkLayer: BLELinkLayer)
    func linkLayerIsPanicSuspended(_ linkLayer: BLELinkLayer) -> Bool
    #if os(iOS)
    func linkLayerIsAppActive(_ linkLayer: BLELinkLayer) -> Bool
    func linkLayer(_ linkLayer: BLELinkLayer, didRequestBluetoothStatusLog context: String)
    #endif
    func linkLayerPeerSummary(_ linkLayer: BLELinkLayer) -> (connected: Int, known: Int, isEmpty: Bool)
    func linkLayerLocalPeerID(_ linkLayer: BLELinkLayer) -> PeerID
    func linkLayerAnnounceElapsed(_ linkLayer: BLELinkLayer, since now: Date) -> TimeInterval
    func linkLayer(_ linkLayer: BLELinkLayer, isCurrentPanicLifecycleGeneration generation: UInt64) -> Bool
    #if DEBUG && os(iOS)
    func linkLayerCachedBackgroundTimeRemaining(_ linkLayer: BLELinkLayer) -> TimeInterval
    #endif
}
