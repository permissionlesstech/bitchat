import BitFoundation
import CoreBluetooth
import Foundation

struct BLEPeripheralLinkState {
    let peripheral: CBPeripheral
    var characteristic: CBCharacteristic?
    var isConnecting: Bool
    var isConnected: Bool
    var lastConnectionAttempt: Date?
    /// True when this pending connect is a speculative wake-on-proximity
    /// background connect (armed on backgrounding/disconnect or restored from
    /// a prior process) rather than an active foreground connect attempt.
    var isBackgroundPendingConnect: Bool = false
    /// Wall-clock time when a speculative background pending connect was armed.
    /// `nil` for connects restored from a prior process whose original arming
    /// time is unknown (treated as oldest for preemption/capping).
    var pendingArmedAt: Date? = nil
    /// When didConnect last fired for this link. Nil for links restored
    /// already-connected (their connect predates this process), which is
    /// exactly the signal redundant-link consolidation needs: a restored
    /// link lives on an old BLE address the peer no longer advertises,
    /// so it must never be kept over a freshly connected duplicate.
    var lastConnectedAt: Date? = nil
    /// Most recently observed valid negative RSSI (dBm) for this peripheral
    /// (ignoring CoreBluetooth's unavailable sentinel `127`). Used to distinguish
    /// close/strong links from fringe bridge links when enforcing the reserved
    /// weak-link central slot budget.
    var lastRSSI: Int? = nil
    var assembler: NotificationStreamAssembler
}

struct BLEDirectLinkState: Equatable {
    let hasPeripheral: Bool
    let hasCentral: Bool

    static let none = BLEDirectLinkState(hasPeripheral: false, hasCentral: false)
    var isConnected: Bool { hasPeripheral || hasCentral }
}

struct BLESubscribedCentralSnapshot {
    let centrals: [CBCentral]
    let peerIDsByCentralUUID: [String: PeerID]

    func central(for peerID: PeerID) -> CBCentral? {
        centrals.first { peerIDsByCentralUUID[$0.identifier.uuidString] == peerID }
    }
}

// BLEDirectLinkState and the identity↔link binding queries live on
// BLELinkBindings; this store owns only physical link state.

/// Owns the PHYSICAL BLE link state (peripheral connections we hold as
/// central, and central subscriptions we serve as peripheral) — CB object
/// handles, connect lifecycles, characteristics, and stream assemblers.
/// Identity↔link bindings live on `BLELinkBindings`. The store has no
/// internal locking: every access must happen on the single owning queue
/// (the BLE queue). Other queues must go through BLEService's
/// `readLinkState`, which hops to that queue. Call `assumeOwnership(of:)`
/// to have debug builds trap any access from the wrong queue.
final class BLELinkStateStore {
    private(set) var peripherals: [String: BLEPeripheralLinkState] = [:]
    private(set) var subscribedCentrals: [CBCentral] = []

    #if DEBUG
    private var ownerQueue: DispatchQueue?
    #endif

    /// Pin the store to its owning queue. Debug-only enforcement; release
    /// builds are unchanged.
    func assumeOwnership(of queue: DispatchQueue) {
        #if DEBUG
        ownerQueue = queue
        #endif
    }

    @inline(__always)
    private func assertOwned() {
        #if DEBUG
        if let queue = ownerQueue {
            dispatchPrecondition(condition: .onQueue(queue))
        }
        #endif
    }

    var peripheralStates: [BLEPeripheralLinkState] {
        assertOwned()
        return Array(peripherals.values)
    }

    var subscribedCentralCount: Int {
        assertOwned()
        return subscribedCentrals.count
    }

    var hasActiveLinks: Bool {
        assertOwned()
        return !subscribedCentrals.isEmpty || peripherals.values.contains { $0.isConnected }
    }

    var connectedOrConnectingPeripheralCount: Int {
        assertOwned()
        var count = 0
        for state in peripherals.values where state.isConnected || state.isConnecting {
            count += 1
        }
        return count
    }

    var connectedPeripheralCount: Int {
        assertOwned()
        var count = 0
        for state in peripherals.values where state.isConnected {
            count += 1
        }
        return count
    }

    static func sanitizedRSSI(_ rssi: Int?) -> Int? {
        guard let rssi, rssi < 0 else { return nil }
        return rssi
    }

    static func isWeakLinkRSSI(
        _ rssi: Int?,
        rssiCeiling: Int = TransportConfig.bleWeakLinkReserveRSSICeiling,
        rssiFloor: Int = TransportConfig.bleWeakLinkReserveRSSIFloor
    ) -> Bool {
        guard let valid = sanitizedRSSI(rssi) else { return false }
        return valid <= rssiCeiling && valid >= rssiFloor
    }

    /// Number of connected or connecting central links whose most recent
    /// observed RSSI sits inside the fringe/weak-link band. Links with unknown
    /// RSSI (`nil`, e.g. restored before rediscovery) are conservatively counted
    /// as non-weak so we do not falsely assume the reserved fringe slot is filled.
    func weakLinkCount(
        rssiCeiling: Int = TransportConfig.bleWeakLinkReserveRSSICeiling,
        rssiFloor: Int = TransportConfig.bleWeakLinkReserveRSSIFloor
    ) -> Int {
        assertOwned()
        var count = 0
        for state in peripherals.values where state.isConnected || state.isConnecting {
            if Self.isWeakLinkRSSI(state.lastRSSI, rssiCeiling: rssiCeiling, rssiFloor: rssiFloor) {
                count += 1
            }
        }
        return count
    }

    var backgroundPendingConnectStates: [BLEPeripheralLinkState] {
        assertOwned()
        return peripherals.values.filter {
            $0.isConnecting && !$0.isConnected && $0.isBackgroundPendingConnect
        }
    }

    /// Picks the oldest speculative/restored background pending connect that
    /// can be safely cancelled to make room for an eligible live discovery or
    /// fresher wake-on-proximity target. Never evicts an active live connect
    /// attempt. Restored (`pendingArmedAt == nil`) entries sort oldest first.
    func oldestEvictablePendingConnect(
        excluding excludedPeripheralID: String? = nil
    ) -> BLEPeripheralLinkState? {
        assertOwned()
        let candidates = peripherals.values.filter { state in
            guard state.isConnecting && !state.isConnected && state.isBackgroundPendingConnect else {
                return false
            }
            if let excludedPeripheralID,
               state.peripheral.identifier.uuidString == excludedPeripheralID {
                return false
            }
            return true
        }
        return candidates.min { lhs, rhs in
            let lhsDate = lhs.pendingArmedAt ?? .distantPast
            let rhsDate = rhs.pendingArmedAt ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            return lhs.peripheral.identifier.uuidString < rhs.peripheral.identifier.uuidString
        }
    }

    func state(forPeripheralID peripheralID: String) -> BLEPeripheralLinkState? {
        assertOwned()
        return peripherals[peripheralID]
    }

    func setPeripheralState(_ state: BLEPeripheralLinkState, for peripheralID: String) {
        assertOwned()
        peripherals[peripheralID] = state
    }

    @discardableResult
    func updatePeripheral(
        _ peripheralID: String,
        _ update: (inout BLEPeripheralLinkState) -> Void
    ) -> BLEPeripheralLinkState? {
        assertOwned()
        guard peripherals[peripheralID] != nil else { return nil }
        update(&peripherals[peripheralID]!)
        return peripherals[peripheralID]
    }

    /// Mutates a peripheral's state in place (creating via `makeDefault` if absent)
    /// without bumping COW refcounts on `assembler.buffer`.
    func modifyPeripheral<Result>(
        _ peripheralID: String,
        default makeDefault: () -> BLEPeripheralLinkState,
        _ body: (inout BLEPeripheralLinkState) -> Result
    ) -> Result {
        assertOwned()
        if peripherals[peripheralID] == nil {
            peripherals[peripheralID] = makeDefault()
        }
        return body(&peripherals[peripheralID]!)
    }

    func beginConnecting(to peripheral: CBPeripheral, at date: Date, rssi: Int? = nil) {
        setPeripheralState(
            BLEPeripheralLinkState(
                peripheral: peripheral,
                characteristic: nil,
                isConnecting: true,
                isConnected: false,
                lastConnectionAttempt: date,
                isBackgroundPendingConnect: false,
                pendingArmedAt: nil,
                lastRSSI: Self.sanitizedRSSI(rssi),
                assembler: NotificationStreamAssembler()
            ),
            for: peripheral.identifier.uuidString
        )
    }

    func updateRSSI(_ rssi: Int, forPeripheralID peripheralID: String) {
        guard let validRSSI = Self.sanitizedRSSI(rssi) else { return }
        updatePeripheral(peripheralID) {
            $0.lastRSSI = validRSSI
        }
    }

    #if os(iOS)
    func beginBackgroundPendingConnect(to peripheral: CBPeripheral, armedAt: Date?) {
        setPeripheralState(
            BLEPeripheralLinkState(
                peripheral: peripheral,
                characteristic: nil,
                isConnecting: true,
                isConnected: false,
                lastConnectionAttempt: nil,
                isBackgroundPendingConnect: true,
                pendingArmedAt: armedAt,
                assembler: NotificationStreamAssembler()
            ),
            for: peripheral.identifier.uuidString
        )
    }
    #endif

    func markConnected(_ peripheral: CBPeripheral, at now: Date = Date()) {
        let peripheralID = peripheral.identifier.uuidString
        if updatePeripheral(peripheralID, {
            $0.isConnecting = false
            $0.isConnected = true
            $0.isBackgroundPendingConnect = false
            $0.pendingArmedAt = nil
            $0.lastConnectedAt = now
        }) == nil {
            setPeripheralState(
                BLEPeripheralLinkState(
                    peripheral: peripheral,
                    characteristic: nil,
                    isConnecting: false,
                    isConnected: true,
                    lastConnectionAttempt: nil,
                    isBackgroundPendingConnect: false,
                    pendingArmedAt: nil,
                    lastConnectedAt: now,
                    assembler: NotificationStreamAssembler()
                ),
                for: peripheralID
            )
        }
    }

    func updateCharacteristic(_ characteristic: CBCharacteristic, forPeripheralID peripheralID: String) {
        updatePeripheral(peripheralID) {
            $0.characteristic = characteristic
        }
    }

    func addSubscribedCentral(_ central: CBCentral) {
        assertOwned()
        guard !subscribedCentrals.contains(central) else { return }
        subscribedCentrals.append(central)
    }

    func removeSubscribedCentral(_ central: CBCentral) {
        assertOwned()
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
    }

    func removePeripheral(_ peripheralID: String) {
        assertOwned()
        peripherals.removeValue(forKey: peripheralID)
    }

    func clearPeripherals() {
        assertOwned()
        peripherals.removeAll()
    }

    func clearCentrals() {
        assertOwned()
        subscribedCentrals.removeAll()
    }

    func clearAll() {
        assertOwned()
        peripherals.removeAll()
        subscribedCentrals.removeAll()
    }
}
