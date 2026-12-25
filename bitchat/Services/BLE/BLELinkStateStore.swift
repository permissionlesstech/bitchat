import BitFoundation
@preconcurrency import CoreBluetooth
import Foundation
import Synchronization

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
    /// Latched at connect admission when the peripheral's discovery RSSI fell
    /// inside the fringe band (`bleFringeLinkRSSIFloor...bleFringeLinkRSSICeiling`).
    /// Fixing the slot class at admission prevents transient RSSI dips on a held
    /// close link from freeing a strong slot and leaking the reserved fringe slot.
    var isFringeLink: Bool = false
    var assembler: NotificationStreamAssembler
}

/// Immutable, thread-safe metadata projection of `BLEPeripheralLinkState`
/// (deliberately omitting `assembler` so cross-queue readers never share or
/// copy `NotificationStreamAssembler.buffer`).
struct BLEPeripheralLinkSnapshot: @unchecked Sendable, Equatable {
    let peripheral: CBPeripheral
    let characteristic: CBCharacteristic?
    let isConnecting: Bool
    let isConnected: Bool
    let lastConnectionAttempt: Date?
    let isBackgroundPendingConnect: Bool
    let pendingArmedAt: Date?
    let lastConnectedAt: Date?
    let isFringeLink: Bool

    init(from state: BLEPeripheralLinkState) {
        self.peripheral = state.peripheral
        self.characteristic = state.characteristic
        self.isConnecting = state.isConnecting
        self.isConnected = state.isConnected
        self.lastConnectionAttempt = state.lastConnectionAttempt
        self.isBackgroundPendingConnect = state.isBackgroundPendingConnect
        self.pendingArmedAt = state.pendingArmedAt
        self.lastConnectedAt = state.lastConnectedAt
        self.isFringeLink = state.isFringeLink
    }

    static func == (lhs: BLEPeripheralLinkSnapshot, rhs: BLEPeripheralLinkSnapshot) -> Bool {
        lhs.peripheral === rhs.peripheral
            && lhs.characteristic === rhs.characteristic
            && lhs.isConnecting == rhs.isConnecting
            && lhs.isConnected == rhs.isConnected
            && lhs.lastConnectionAttempt == rhs.lastConnectionAttempt
            && lhs.isBackgroundPendingConnect == rhs.isBackgroundPendingConnect
            && lhs.pendingArmedAt == rhs.pendingArmedAt
            && lhs.lastConnectedAt == rhs.lastConnectedAt
            && lhs.isFringeLink == rhs.isFringeLink
    }
}

/// Lock-backed, non-blocking read projection of `BLELinkStateStore` plus the
/// published peripheral GATT characteristic. Updated atomically on `bleQueue`
/// so cross-queue readers (`messageQueue`, `mesh.sync`, main, tests) never
/// block on `bleQueue.sync` or CoreBluetooth XPC stalls.
struct BLELinkStateSnapshot: @unchecked Sendable {
    fileprivate(set) var peripherals: [String: BLEPeripheralLinkSnapshot] = [:]
    fileprivate(set) var subscribedCentrals: [CBCentral] = []
    fileprivate(set) var publishedCharacteristic: CBMutableCharacteristic?

    var peripheralStates: [BLEPeripheralLinkSnapshot] {
        Array(peripherals.values)
    }

    var hasActiveLinks: Bool {
        !subscribedCentrals.isEmpty || peripherals.values.contains { $0.isConnected }
    }

    func state(forPeripheralID peripheralID: String) -> BLEPeripheralLinkSnapshot? {
        peripherals[peripheralID]
    }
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
/// central, central subscriptions we serve as peripheral, and the published
/// peripheral GATT characteristic) — CB object handles, connect lifecycles,
/// characteristics, and stream assemblers. Identity↔link bindings live on
/// `BLELinkBindings`.
///
/// Mutations and direct store reads remain confined to the owning `bleQueue`
/// (enforced in DEBUG via `assumeOwnership(of:)`). Structural link metadata is
/// mirrored under a leaf `Mutex<BLELinkStateSnapshot>` so cross-queue readers
/// via `readSnapshot(_:)` / `BLELinkLayer.readLinkState(_:)` never need
/// `bleQueue.sync` and cannot stall behind CoreBluetooth XPC barriers.
final class BLELinkStateStore: @unchecked Sendable {
    private(set) var peripherals: [String: BLEPeripheralLinkState] = [:]
    private(set) var subscribedCentrals: [CBCentral] = []
    private var _publishedCharacteristic: CBMutableCharacteristic?
    private let snapshotLock = Mutex(BLELinkStateSnapshot())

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

    /// Non-blocking, lock-backed read of physical link metadata. Safe from any
    /// queue (`messageQueue`, `mesh.sync`, `bleQueue`, main, tests); `snapshotLock`
    /// is strictly a leaf lock and never held across CoreBluetooth calls.
    func readSnapshot<T>(_ body: (BLELinkStateSnapshot) -> T) -> T {
        let snapshot = snapshotLock.withLock { $0 }
        return body(snapshot)
    }

    var publishedCharacteristic: CBMutableCharacteristic? {
        assertOwned()
        return _publishedCharacteristic
    }

    func setPublishedCharacteristic(_ characteristic: CBMutableCharacteristic?) {
        assertOwned()
        _publishedCharacteristic = characteristic
        snapshotLock.withLock { $0.publishedCharacteristic = characteristic }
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

    static func isFringeRSSI(
        _ rssi: Int?,
        rssiCeiling: Int = TransportConfig.bleFringeLinkRSSICeiling,
        rssiFloor: Int = TransportConfig.bleFringeLinkRSSIFloor
    ) -> Bool {
        guard let rssi, rssi < 0 else { return false }
        return rssi <= rssiCeiling && rssi >= rssiFloor
    }

    /// Number of connected or connecting central links admitted as fringe links.
    /// Restored or speculative background links default to `false` so they never
    /// falsely claim the reserved foreground fringe slot is filled.
    var fringeLinkCount: Int {
        assertOwned()
        var count = 0
        for state in peripherals.values where (state.isConnected || state.isConnecting) && state.isFringeLink {
            count += 1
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
        let projected = BLEPeripheralLinkSnapshot(from: state)
        snapshotLock.withLock { $0.peripherals[peripheralID] = projected }
    }

    @discardableResult
    func updatePeripheral(
        _ peripheralID: String,
        _ update: (inout BLEPeripheralLinkState) -> Void
    ) -> BLEPeripheralLinkState? {
        assertOwned()
        guard peripherals[peripheralID] != nil else { return nil }
        update(&peripherals[peripheralID]!)
        let updated = peripherals[peripheralID]!
        let projected = BLEPeripheralLinkSnapshot(from: updated)
        snapshotLock.withLock { $0.peripherals[peripheralID] = projected }
        return updated
    }

    /// Mutates a peripheral's state in place (creating via `makeDefault` if absent)
    /// without bumping COW refcounts on `assembler.buffer`. Skips acquiring the
    /// snapshot lock on hot RX stream updates when only `assembler` changed.
    func modifyPeripheral<Result>(
        _ peripheralID: String,
        default makeDefault: () -> BLEPeripheralLinkState,
        _ body: (inout BLEPeripheralLinkState) -> Result
    ) -> Result {
        assertOwned()
        let existed = peripherals[peripheralID] != nil
        if !existed {
            peripherals[peripheralID] = makeDefault()
        }
        let before = existed ? BLEPeripheralLinkSnapshot(from: peripherals[peripheralID]!) : nil
        let result = body(&peripherals[peripheralID]!)
        let after = BLEPeripheralLinkSnapshot(from: peripherals[peripheralID]!)
        if !existed || before != after {
            snapshotLock.withLock { $0.peripherals[peripheralID] = after }
        }
        return result
    }

    func beginConnecting(to peripheral: CBPeripheral, at date: Date, isFringeLink: Bool = false) {
        setPeripheralState(
            BLEPeripheralLinkState(
                peripheral: peripheral,
                characteristic: nil,
                isConnecting: true,
                isConnected: false,
                lastConnectionAttempt: date,
                isBackgroundPendingConnect: false,
                pendingArmedAt: nil,
                isFringeLink: isFringeLink,
                assembler: NotificationStreamAssembler()
            ),
            for: peripheral.identifier.uuidString
        )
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
        let updatedCentrals = subscribedCentrals
        snapshotLock.withLock { $0.subscribedCentrals = updatedCentrals }
    }

    func removeSubscribedCentral(_ central: CBCentral) {
        assertOwned()
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
        let updatedCentrals = subscribedCentrals
        snapshotLock.withLock { $0.subscribedCentrals = updatedCentrals }
    }

    func removePeripheral(_ peripheralID: String) {
        assertOwned()
        peripherals.removeValue(forKey: peripheralID)
        snapshotLock.withLock { _ = $0.peripherals.removeValue(forKey: peripheralID) }
    }

    func clearPeripherals() {
        assertOwned()
        peripherals.removeAll()
        snapshotLock.withLock { $0.peripherals.removeAll() }
    }

    func clearCentrals() {
        assertOwned()
        subscribedCentrals.removeAll()
        snapshotLock.withLock { $0.subscribedCentrals.removeAll() }
    }

    func clearAll() {
        assertOwned()
        peripherals.removeAll()
        subscribedCentrals.removeAll()
        snapshotLock.withLock {
            $0.peripherals.removeAll()
            $0.subscribedCentrals.removeAll()
        }
    }

    func resetForIdentityRotation(preservingSubscribedCentrals: Bool) {
        assertOwned()
        peripherals.removeAll()
        if !preservingSubscribedCentrals {
            subscribedCentrals.removeAll()
        }
    }
}
