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
/// `BLELinkLayer`'s dedicated `bleQueue`. The CoreBluetooth managers and the
/// write/notification buffers never leave `BLELinkLayer`. Peripheral, central
/// and characteristic handles do cross this port: the engine gets them from
/// link snapshots and passes them back, but must not call methods on them that
/// change a link.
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
    /// Cancels a redundant connection and starts its discovery cooldown. With
    /// `survivorUUIDs`, only while at least one of them is still connected, so
    /// an in-flight disconnect cannot tear down the peer's replacement link.
    case retireRedundantPeripheral(uuid: String, survivorUUIDs: [String] = [])
    case clearRedundantLinkCooldowns(peripheralIDs: Set<String>)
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
    func linkLayerDidEmit(_ event: BLELinkEvent)
    func linkLayerDidUpdateBluetoothState(_ state: CBManagerState)
    func linkLayerDidBecomeReadyForPostSubscribeAnnounce(
        sendAnnounce: Bool,
        afterDelay delay: TimeInterval?
    )
    func linkLayerDidRunMaintenance(
        plan: BLEMaintenancePlan,
        hasActiveLinks: Bool,
        hasNoPeers: Bool,
        now: Date
    )
    func linkLayerDidRequestConnectivityCheck()
    func linkLayerIsPanicSuspended() -> Bool
    #if os(iOS)
    func linkLayerIsAppActive() -> Bool
    func linkLayerDidRequestBluetoothStatusLog(context: String)
    #endif
    func linkLayerPeerSummary() -> (connected: Int, known: Int, isEmpty: Bool)
    func linkLayerLocalPeerID() -> PeerID
    func linkLayerAnnounceElapsed(since now: Date) -> TimeInterval
    func linkLayerIsCurrentPanicLifecycleGeneration(_ generation: UInt64) -> Bool
    #if DEBUG && os(iOS)
    func linkLayerCachedBackgroundTimeRemaining() -> TimeInterval
    #endif
}
