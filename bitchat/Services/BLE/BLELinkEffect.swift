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

/// A condition that the mesh engine attaches to bytes that may leave only
/// while it holds. `BLELinkLayer` asks it on `bleQueue`, in the turn that
/// gives the bytes to CoreBluetooth: at the first attempt, and again each
/// time it takes the bytes out of a backpressure buffer. It drops bytes
/// whose condition no longer holds, and does not know what the condition
/// means. The closure must not wait for the engine queue.
typealias BLEOutboundCondition = @Sendable () -> Bool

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
        priority: BLEOutboundWritePriority,
        onlyIf: BLEOutboundCondition?
    )
    case notifyCentrals(
        data: Data,
        centrals: [CBCentral],
        characteristic: CBMutableCharacteristic,
        context: String,
        onlyIf: BLEOutboundCondition?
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
