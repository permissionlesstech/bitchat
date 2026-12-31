//
// BLELinkLayer.swift
// bitchat
//
// bleQueue-confined physical Bluetooth link layer owning CoreBluetooth
// managers, BLERadioController, physical link state, and write/notification
// backpressure buffers. See docs/BLE-ARCHITECTURE-V3.md.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation

final class BLELinkLayer: NSObject, @unchecked Sendable {

    // MARK: - Queue & Ownership

    let bleQueue = DispatchQueue(label: "mesh.bluetooth", qos: .userInitiated)
    private let bleQueueKey = DispatchSpecificKey<Void>()

    var isOnBLEQueue: Bool {
        DispatchQueue.getSpecific(key: bleQueueKey) != nil
    }

    var currentBluetoothState: CBManagerState {
        centralManager?.state ?? .unknown
    }

    // MARK: - Collaborators

    weak var delegate: BLELinkLayerDelegate?
    private let recentTrafficTracker: BLERecentTrafficMonitor
    let logRateLimiter: BLELogRateLimiter
    private let shouldInitializeBluetoothManagers: Bool
    /// Whether real CoreBluetooth managers were initialized. When false (unit
    /// tests), the maintenance timer is not started: it only drains BLE
    /// writes/notifications and re-announces, which is meaningless without
    /// Bluetooth. Leaving it running in the test process is pure background
    /// churn that aggravates flaky exit hangs.
    private let meshBackgroundEnabled: Bool

    // MARK: - bleQueue-Confined Physical State

    let linkStateStore = BLELinkStateStore()
    private(set) var centralManager: CBCentralManager?
    private(set) var peripheralManager: CBPeripheralManager?
    var characteristic: CBMutableCharacteristic? {
        get { linkStateStore.publishedCharacteristic }
        set { linkStateStore.setPublishedCharacteristic(newValue) }
    }

    // Queue for notifications that failed due to full queue (bleQueue-owned).
    var pendingNotifications = BLEOutboundNotificationBuffer<CBCentral>()
    // Backpressure logging fires per fragment during media transfers (hundreds
    // of lines per image); sampled via this counter (bleQueue-owned).
    var notificationBackpressureLogCount = 0

    // Accumulate long write chunks per central until a full frame decodes (bleQueue-owned).
    var pendingWriteBuffers = BLEInboundWriteBuffer()

    // Per-peripheral write backpressure (bleQueue-owned).
    var pendingPeripheralWrites = BLEOutboundWriteBuffer()

    // Bounded GATT service-discovery retry attempts per peripheral UUID (bleQueue-owned).
    static let maxServiceDiscoveryRetries = 3
    var serviceDiscoveryRetryCounts: [String: Int] = [:]

    // Central-role peripherals awaiting `didUpdateNotificationStateFor` before
    // firing the fallback post-subscribe announce (bleQueue-owned).
    var postSubscribeAnnouncePendingPeripherals: Set<String> = []

    // CoreBluetooth restoration & advertising retry tracking (bleQueue-owned).
    var centralRestoredFromState = false
    var peripheralRestoredNeedsAdvertisingRestart = false
    var peripheralAdvertisingRetryCount = 0
    static let maxPeripheralAdvertisingRetries = 3

    // BCH-01-004: Rate-limiting for subscription-triggered announces (bleQueue-owned).
    var subscriptionAnnounceLimiter = BLESubscriptionAnnounceLimiter()

    // Bounded iOS background task assertion keeping multi-hop background BLE
    // handshakes and local notifications alive until completion.
    private let backgroundWakeCoordinator = BLEBackgroundWakeCoordinator()

    // Maintenance timer (bleQueue-confined).
    private var maintenanceTimer: DispatchSourceTimer?
    private(set) var maintenanceCounter = 0
    private var maintenanceIntervalSeconds: TimeInterval = TransportConfig.bleMaintenanceInterval
    private(set) var lastMaintenanceAt = Date.distantPast

    // Radio controller (central-role discovery, connection budget, scan duty).
    private(set) lazy var radio = BLERadioController(
        queue: bleQueue,
        linkStateStore: linkStateStore,
        recentTraffic: recentTrafficTracker
    )

    // MARK: - Initialization & Lifecycle

    init(
        shouldInitializeBluetoothManagers: Bool,
        recentTrafficTracker: BLERecentTrafficMonitor,
        logRateLimiter: BLELogRateLimiter
    ) {
        self.shouldInitializeBluetoothManagers = shouldInitializeBluetoothManagers
        self.meshBackgroundEnabled = shouldInitializeBluetoothManagers
        self.recentTrafficTracker = recentTrafficTracker
        self.logRateLimiter = logRateLimiter
        super.init()

        bleQueue.setSpecific(key: bleQueueKey, value: ())
        // Link state is owned exclusively by bleQueue; debug builds trap direct
        // access from another queue (cross-queue reads use readLinkState).
        linkStateStore.assumeOwnership(of: bleQueue)
        radio.delegate = self
        radio.peripheralDelegate = self
    }

    deinit {
        backgroundWakeCoordinator.endWakeWindow()
        maintenanceTimer?.cancel()
        radio.stopDutyCycle()
        centralManager?.delegate = nil
        peripheralManager?.delegate = nil
        if let central = centralManager, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }
        if let peripheral = peripheralManager, peripheral.state == .poweredOn, peripheral.isAdvertising {
            peripheral.stopAdvertising()
        }
    }

    // MARK: - Host Convenience Bridges

    /// Fails closed: without a delegate nobody can confirm that the panic wipe
    /// is over, so the radio must not scan, connect, advertise or send.
    var isPanicSuspended: Bool {
        delegate?.linkLayerIsPanicSuspended() ?? true
    }

    #if os(iOS)
    var isAppActive: Bool {
        delegate?.linkLayerIsAppActive() ?? true
    }
    #endif

    var localPeerID: PeerID {
        delegate?.linkLayerLocalPeerID() ?? PeerID(str: "")
    }

    func emitLinkEvent(_ event: BLELinkEvent) {
        delegate?.linkLayerDidEmit(event)
    }

    func extendBackgroundWakeIfNeeded(
        reason: String,
        duration: TimeInterval = TransportConfig.bleBackgroundWakeLeaseSeconds
    ) {
        #if os(iOS)
        guard !isAppActive, !isPanicSuspended else { return }
        backgroundWakeCoordinator.extendWakeWindow(reason: reason, duration: duration)
        #else
        _ = reason
        _ = duration
        #endif
    }

    func endBackgroundWakeWindow() {
        backgroundWakeCoordinator.endWakeWindow()
    }

    // MARK: - CoreBluetooth Setup & Advertising

    func initializeBluetoothManagersIfNeeded() {
        guard shouldInitializeBluetoothManagers,
              centralManager == nil,
              peripheralManager == nil,
              !isPanicSuspended else { return }

        // On iOS, retain the restoration identifiers even when construction
        // was deferred by a pending panic-recovery latch.
        #if os(iOS)
        let centralOptions: [String: Any] = [
            CBCentralManagerOptionRestoreIdentifierKey:
                BLEService.centralRestorationID
        ]
        centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: centralOptions
        )

        let peripheralOptions: [String: Any] = [
            CBPeripheralManagerOptionRestoreIdentifierKey:
                BLEService.peripheralRestorationID
        ]
        peripheralManager = CBPeripheralManager(
            delegate: self,
            queue: bleQueue,
            options: peripheralOptions
        )
        #else
        centralManager = CBCentralManager(delegate: self, queue: bleQueue)
        peripheralManager = CBPeripheralManager(delegate: self, queue: bleQueue)
        #endif
        radio.central = centralManager
    }

    /// Starts or replaces peripheral advertising cleanly on `bleQueue`,
    /// stopping any active advert first so CoreBluetooth never rejects a
    /// forced restart with "Advertising has already started."
    func restartPeripheralAdvertising(on pm: CBPeripheralManager) {
        dispatchPrecondition(condition: .onQueue(bleQueue))
        guard !isPanicSuspended, pm.state == .poweredOn else { return }
        peripheralRestoredNeedsAdvertisingRestart = false
        if pm.isAdvertising {
            pm.stopAdvertising()
        }
        pm.startAdvertising(BLERadioController.advertisementData())
    }

    /// Cancels a peripheral connection only while `centralManager` is `.poweredOn`,
    /// retaining the handle through `BLERadioController` until completion.
    func cancelPeripheralConnectionIfPoweredOn(_ peripheral: CBPeripheral, expected: Bool = false) {
        dispatchPrecondition(condition: .onQueue(bleQueue))
        guard let central = centralManager else { return }
        _ = radio.cancelPeripheralConnection(peripheral, using: central, expected: expected)
    }

    /// Defers `cancelPeripheralConnection` onto the next `bleQueue` turn so
    /// CoreBluetooth delegate callbacks (`_handleMsg:`) finish unwinding before
    /// issuing a synchronous XPC barrier (`-[CBXpcConnection _sendBarrier]`).
    /// The barrier can still block `bleQueue` in that turn, and then each caller
    /// that waits for the queue waits too. `readLinkState` does not wait.
    func scheduleCancelPeripheralConnectionIfPoweredOn(_ peripheral: CBPeripheral, expected: Bool = false) {
        bleQueue.async { [weak self] in
            self?.cancelPeripheralConnectionIfPoweredOn(peripheral, expected: expected)
        }
    }

    /// Ensures the BitChat GATT service is published and peripheral advertising
    /// is running when Bluetooth is `.poweredOn`. Must run on `bleQueue`.
    func ensurePeripheralAdvertisingIfPoweredOn() {
        dispatchPrecondition(condition: .onQueue(bleQueue))
        guard !isPanicSuspended,
              let pm = peripheralManager,
              pm.state == .poweredOn else { return }
        if characteristic == nil {
            pm.removeAllServices()
            let newCharacteristic = CBMutableCharacteristic(
                type: BLEService.characteristicUUID,
                properties: Self.peripheralCharacteristicProperties,
                value: nil,
                permissions: Self.peripheralCharacteristicPermissions
            )
            characteristic = newCharacteristic
            let service = CBMutableService(type: BLEService.serviceUUID, primary: true)
            service.characteristics = [newCharacteristic]
            peripheralRestoredNeedsAdvertisingRestart = false
            pm.add(service)
            return
        }
        if !pm.isAdvertising || peripheralRestoredNeedsAdvertisingRestart {
            restartPeripheralAdvertising(on: pm)
        }
    }

    // MARK: - Downward Effect Execution (Engine → bleQueue)

    func apply(_ effects: [BLELinkEffect]) {
        for effect in effects {
            apply(effect)
        }
    }

    func apply(_ effect: BLELinkEffect) {
        switch effect {
        case let .writePeripheral(data, peripheral, characteristic, priority):
            writeOrEnqueue(data, to: peripheral, characteristic: characteristic, priority: priority)

        case let .notifyCentrals(data, centrals, characteristic, context):
            notifyOrEnqueueOnBLEQueue(
                data: data,
                centrals: centrals,
                characteristic: characteristic,
                context: context
            )

        case let .beginFragmentScanPause(token, duration):
            bleQueue.async { [weak self] in
                self?.radio.beginFragmentScanPause(token: token, duration: duration)
            }

        case let .endFragmentScanPause(token):
            bleQueue.async { [weak self] in
                self?.radio.endFragmentScanPause(token: token)
            }

        case let .retireRedundantPeripheral(uuid):
            bleQueue.async { [weak self] in
                guard let self,
                      let state = self.linkStateStore.state(forPeripheralID: uuid) else { return }
                self.radio.recordRedundantLinkRetirement(peripheralID: uuid)
                self.discardPeripheralLinkPhysical(uuid)
                self.cancelPeripheralConnectionIfPoweredOn(state.peripheral, expected: true)
            }

        #if os(iOS)
        case .performBackgroundWakeMaintenanceIfStale:
            bleQueue.async { [weak self] in
                self?.performBackgroundWakeMaintenanceIfStale()
            }
        #endif
        }
    }

    // MARK: - Lock-Backed Physical Snapshots (never blocks on bleQueue)

    func readLinkState<T>(_ body: (BLELinkStateSnapshot) -> T) -> T {
        linkStateStore.readSnapshot(body)
    }

    func snapshotAllLinks() -> (
        peripheralStates: [BLEPeripheralLinkSnapshot],
        subscribedCentrals: [CBCentral],
        characteristic: CBMutableCharacteristic?
    ) {
        readLinkState { snapshot in
            (snapshot.peripheralStates, snapshot.subscribedCentrals, snapshot.publishedCharacteristic)
        }
    }

    func snapshotDirectLinks(preferredPeripheralUUID: String?) -> (
        peripheralState: BLEPeripheralLinkSnapshot?,
        subscribedCentrals: [CBCentral],
        characteristic: CBMutableCharacteristic?
    ) {
        readLinkState { snapshot in
            (
                preferredPeripheralUUID.flatMap { snapshot.state(forPeripheralID: $0) },
                snapshot.subscribedCentrals,
                snapshot.publishedCharacteristic
            )
        }
    }

    // MARK: - Outbound Physical Writes & Notifications

    private func writeOrEnqueue(
        _ data: Data,
        to peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        priority: BLEOutboundWritePriority
    ) {
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            let uuid = peripheral.identifier.uuidString
            if peripheral.canSendWriteWithoutResponse {
                peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
            } else {
                let result = self.pendingPeripheralWrites.enqueue(
                    data: data,
                    for: uuid,
                    priority: priority,
                    capBytes: TransportConfig.blePendingWriteBufferCapBytes
                )

                switch result {
                case .oversized(let bytes):
                    SecureLogger.warning("⚠️ Dropping oversized write chunk (\(bytes)B) for peripheral \(uuid)", category: .ble)
                case let .enqueued(trimmedBytes, remainingBytes) where trimmedBytes > 0:
                    SecureLogger.warning("📉 Trimmed pending write buffer for \(uuid) by \(trimmedBytes)B to \(remainingBytes)B", category: .ble)
                case .enqueued:
                    break
                }
            }
        }
    }

    /// Writes immediately or synchronously admits the packet to this
    /// peripheral's bounded retry queue. Callers on the engine queue must have
    /// already verified link authentication/bindings before invoking.
    func writeOrEnqueueIfAccepted(
        _ data: Data,
        to peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        priority: BLEOutboundWritePriority
    ) -> Bool {
        let uuid = peripheral.identifier.uuidString
        let accept = { [self] in
            guard let state = linkStateStore.state(forPeripheralID: uuid),
                  state.isConnected,
                  state.characteristic?.uuid == characteristic.uuid else {
                return false
            }

            if peripheral.canSendWriteWithoutResponse {
                peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
                return true
            }

            let attempt = pendingPeripheralWrites.enqueueReportingAcceptance(
                data: data,
                for: uuid,
                priority: priority,
                capBytes: TransportConfig.blePendingWriteBufferCapBytes
            )
            switch attempt.result {
            case .oversized(let bytes):
                SecureLogger.warning("⚠️ Rejecting oversized write chunk (\(bytes)B) for peripheral \(uuid)", category: .ble)
            case let .enqueued(trimmedBytes, remainingBytes) where trimmedBytes > 0:
                SecureLogger.warning("📉 Trimmed pending write buffer for \(uuid) by \(trimmedBytes)B to \(remainingBytes)B", category: .ble)
            case .enqueued:
                break
            }
            return attempt.accepted
        }

        if isOnBLEQueue {
            return accept()
        }
        // queue-contract-ok: courier mail keeps its stored copy until a link
        // accepts the packet, so the engine needs the answer now.
        return bleQueue.sync(execute: accept)
    }

    /// Synchronously notifies or admits a notification into the bounded retry
    /// queue. Callers on the engine queue must have already filtered `centrals`
    /// for any authenticated-link eligibility requirements.
    func notifyOrEnqueueIfAccepted(
        data: Data,
        centrals: [CBCentral],
        characteristic: CBMutableCharacteristic,
        context: String
    ) -> Bool {
        guard !centrals.isEmpty else { return false }
        let accept = { [self] in
            if peripheralManager?.updateValue(data, for: characteristic, onSubscribedCentrals: centrals) == true {
                return true
            }
            return enqueuePendingNotificationIfAccepted(
                data: data,
                centrals: centrals,
                context: context
            )
        }
        if isOnBLEQueue {
            return accept()
        }
        // queue-contract-ok: when no link accepts the packet, the engine floods
        // it or keeps the courier copy, so it needs the answer now.
        return bleQueue.sync(execute: accept)
    }

    private func notifyOrEnqueueOnBLEQueue(
        data: Data,
        centrals: [CBCentral],
        characteristic: CBMutableCharacteristic,
        context: String
    ) {
        guard !isPanicSuspended else { return }
        bleQueue.async { [weak self] in
            guard let self = self, !self.isPanicSuspended else { return }
            let success = self.peripheralManager?.updateValue(
                data,
                for: characteristic,
                onSubscribedCentrals: centrals
            ) ?? false
            if !success {
                // Notification queue full - queue for retry to prevent silent
                // packet loss. This is critical for fragment delivery.
                self.enqueuePendingNotification(data: data, centrals: centrals, context: context)
            }
        }
    }

    private func enqueuePendingNotification(data: Data, centrals: [CBCentral]?, context: String) {
        guard !isPanicSuspended else { return }
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isPanicSuspended else { return }
            let result = self.pendingNotifications.enqueue(
                data: data,
                targets: centrals,
                capCount: TransportConfig.blePendingNotificationsCapCount
            )

            if case let .enqueued(count) = result {
                self.logBackpressureSampled("📋 Queued \(context) packet for retry (pending=\(count))")
                return
            }

            // Primary ring is full: stage into the bounded readiness-driven
            // FIFO overflow backlog (drained by `peripheralManagerIsReady`)
            // instead of spawning an independent 80-attempt polling timer per
            // packet.
            let maxAttempts = max(1, TransportConfig.bleNotificationRetryMaxAttempts)
            let retryWindowSeconds = Double(
                TransportConfig.bleNotificationRetryDelayMs * maxAttempts * (maxAttempts + 1) / 2
            ) / 1_000.0
            let now = Date()
            let admitted = self.pendingNotifications.enqueueOverflow(
                data: data,
                targets: centrals,
                expiresAt: now.addingTimeInterval(retryWindowSeconds),
                maxOverflowCount: max(TransportConfig.blePendingNotificationsCapCount * 8, 1024),
                now: now
            )
            if admitted {
                self.logBackpressureSampled(
                    "📋 Staged \(context) packet into overflow backlog (pending=\(self.pendingNotifications.count), overflow=\(self.pendingNotifications.overflowCount))"
                )
            } else {
                SecureLogger.error(
                    "❌ Dropping \(context) packet: notification overflow backlog full (pending=\(self.pendingNotifications.count), overflow=\(self.pendingNotifications.overflowCount))",
                    category: .ble
                )
            }
        }
    }

    /// Synchronously admits a notification to the link-specific retry queue.
    /// Destructive courier handoff uses this result as its commit point, so a
    /// full process-local queue must be reported as rejection, not success.
    private func enqueuePendingNotificationIfAccepted(
        data: Data,
        centrals: [CBCentral],
        context: String
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(bleQueue))
        let result = pendingNotifications.enqueue(
            data: data,
            targets: centrals,
            capCount: TransportConfig.blePendingNotificationsCapCount
        )
        switch result {
        case let .enqueued(count):
            SecureLogger.debug("📋 Queued \(context) packet for retry (pending=\(count))", category: .ble)
            return true
        case let .full(count):
            SecureLogger.warning("⚠️ Rejecting \(context) packet: notification queue full (pending=\(count))", category: .ble)
            return false
        }
    }

    func drainPendingWrites(for peripheral: CBPeripheral) {
        let uuid = peripheral.identifier.uuidString
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isPanicSuspended else { return }
            guard let state = self.linkStateStore.state(forPeripheralID: uuid), let ch = state.characteristic else { return }

            self.pendingPeripheralWrites.drain(for: uuid) { item in
                guard peripheral.canSendWriteWithoutResponse else { return false }
                peripheral.writeValue(item.data, for: ch, type: .withoutResponse)
                return true
            }
        }
    }

    func drainPendingNotificationsIfPossible() {
        guard !pendingNotifications.isEmpty else { return }
        drainPendingNotifications(logPrefix: "🔄 Periodic drain: sent")
    }

    private func drainAllPendingWrites() {
        guard !pendingPeripheralWrites.isEmpty else { return }
        let uuids = pendingPeripheralWrites.peripheralIDs
        for uuid in uuids {
            guard let state = linkStateStore.state(forPeripheralID: uuid), state.isConnected else { continue }
            drainPendingWrites(for: state.peripheral)
        }
    }

    // MARK: - Maintenance & Cadence (bleQueue-confined)

    /// Creates and starts the periodic maintenance timer if it is not already
    /// running. Serialized onto `bleQueue` so `maintenanceTimer` and
    /// `maintenanceIntervalSeconds` stay strictly bleQueue-confined across
    /// start, cadence updates, and shutdown.
    func startMaintenanceTimer() {
        let start: @Sendable () -> Void = { [weak self] in
            guard let self,
                  !self.isPanicSuspended,
                  self.meshBackgroundEnabled,
                  self.maintenanceTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.bleQueue)
            self.maintenanceIntervalSeconds = TransportConfig.bleMaintenanceInterval
            timer.schedule(
                deadline: .now() + TransportConfig.bleMaintenanceInterval,
                repeating: TransportConfig.bleMaintenanceInterval,
                leeway: .seconds(TransportConfig.bleMaintenanceLeewaySeconds)
            )
            timer.setEventHandler { [weak self] in
                self?.performMaintenance()
            }
            timer.resume()
            self.maintenanceTimer = timer
        }
        if isOnBLEQueue {
            start()
        } else {
            // Async preserves FIFO ordering ahead of `startRadio`'s scan/advert
            // block without ever stalling the main thread behind CoreBluetooth XPC.
            bleQueue.async(execute: start)
        }
    }

    /// Stretches the maintenance timer when completely idle (no active links,
    /// no known peers, no queued candidates, no pending buffers) and snaps
    /// back to the standard active cadence as soon as peers, candidates, or
    /// traffic return so fragment stall recovery and retries stay unchanged.
    /// Must run on `bleQueue`.
    private func updateMaintenanceCadence(isIdle: Bool) {
        guard let timer = maintenanceTimer else { return }
        let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let targetInterval: TimeInterval
        let targetLeeway: DispatchTimeInterval
        if isIdle {
            targetInterval = isLowPower ? 20.0 : 15.0
            targetLeeway = .seconds(3)
        } else {
            targetInterval = TransportConfig.bleMaintenanceInterval
            targetLeeway = .seconds(TransportConfig.bleMaintenanceLeewaySeconds)
        }
        guard targetInterval != maintenanceIntervalSeconds else { return }
        maintenanceIntervalSeconds = targetInterval
        timer.schedule(deadline: .now() + targetInterval, repeating: targetInterval, leeway: targetLeeway)
    }

    private func isCompletelyIdle(hasActiveLinks: Bool, hasNoPeers: Bool) -> Bool {
        !hasActiveLinks
            && hasNoPeers
            && radio.candidateCount == 0
            && pendingNotifications.isEmpty
            && pendingPeripheralWrites.isEmpty
    }

    func wakeMaintenanceCadenceIfNeeded() {
        updateMaintenanceCadence(isIdle: false)
    }

    func performMaintenance() {
        guard !isPanicSuspended else { return }
        maintenanceCounter += 1
        let now = Date()
        lastMaintenanceAt = now

        let hasActiveLinks = linkStateStore.hasActiveLinks
        let peerSummary = delegate?.linkLayerPeerSummary() ?? (connected: 0, known: 0, isEmpty: true)
        let connectedCount = peerSummary.connected
        let hasNoPeers = peerSummary.isEmpty
        let elapsed = delegate?.linkLayerAnnounceElapsed(since: now) ?? .greatestFiniteMagnitude
        let recentSeen = recentTrafficTracker.hasTraffic(within: 5.0, now: now)
        let plan = BLEMaintenancePolicy.plan(
            cycle: maintenanceCounter,
            connectedCount: connectedCount,
            elapsedSinceLastAnnounce: elapsed,
            hasRecentTraffic: recentSeen
        )

        if plan.shouldEnsureAdvertising {
            ensurePeripheralAdvertisingIfPoweredOn()
        }

        radio.pruneExpiredPendingConnects(now: now)
        radio.updateScanningDutyCycle(connectedCount: connectedCount)
        radio.updateRSSIThreshold(connectedCount: connectedCount)

        if radio.candidateCount > 0 {
            radio.tryConnectFromQueue()
        }

        delegate?.linkLayerDidRunMaintenance(
            plan: plan,
            hasActiveLinks: hasActiveLinks,
            hasNoPeers: hasNoPeers,
            now: now
        )

        // Backup drain in case CoreBluetooth's ready callbacks are missed or
        // delayed.
        drainPendingNotificationsIfPossible()
        drainAllPendingWrites()

        let isIdle = isCompletelyIdle(hasActiveLinks: hasActiveLinks, hasNoPeers: hasNoPeers)
        updateMaintenanceCadence(isIdle: isIdle)

        if plan.shouldResetCounter {
            maintenanceCounter = 0
        }
    }

    func pruneConnectionTimeouts(before cutoff: Date) {
        radio.pruneConnectionTimeouts(before: cutoff)
    }

    #if os(iOS)
    /// Catch-up maintenance for background wake windows (bleQueue-confined).
    /// Rate-limited to the normal maintenance cadence so a burst of inbound
    /// packets during one wake still runs at most one extra pass.
    private func performBackgroundWakeMaintenanceIfStale() {
        guard meshBackgroundEnabled,
              !isAppActive,
              Date().timeIntervalSince(lastMaintenanceAt) >= TransportConfig.bleMaintenanceInterval else { return }
        performMaintenance()
    }
    #endif

    // MARK: - Radio Lifecycle Commands

    func startRadio(lifecycleGeneration: UInt64) {
        initializeBluetoothManagersIfNeeded()
        // Restart the maintenance timer if a prior stopServices() cancelled it
        // (e.g. the panic flow), otherwise periodic announces, peer
        // reconciliation and cache cleanup would never resume until app restart.
        startMaintenanceTimer()
        bleQueue.async { [weak self] in
            guard let self,
                  self.delegate?.linkLayerIsCurrentPanicLifecycleGeneration(lifecycleGeneration) == true else { return }
            self.radio.startScanning()
            // Restart peripheral advertising if Bluetooth is already powered on
            // (e.g. after stopServicesImmediatelyForPanic() stopped advertising
            // without tearing down the CBPeripheralManager).
            self.ensurePeripheralAdvertisingIfPoweredOn()
        }
    }

    func sendLeaveFrameToActiveLinks(_ data: Data, priority: BLEOutboundWritePriority) {
        let snapshot = snapshotAllLinks()

        for state in snapshot.peripheralStates where state.isConnected {
            if let characteristic = state.characteristic {
                writeOrEnqueue(data, to: state.peripheral, characteristic: characteristic, priority: priority)
            }
        }

        if !snapshot.subscribedCentrals.isEmpty, let ch = snapshot.characteristic {
            bleQueue.async { [weak self] in
                _ = self?.peripheralManager?.updateValue(data, for: ch, onSubscribedCentrals: nil)
            }
        }
    }

    func shutdownRadioAndDisconnectPeripherals() {
        backgroundWakeCoordinator.endWakeWindow()
        // Tear the radio down on bleQueue so shutdown cannot race delegate
        // callbacks or in-flight scan-resume work.
        // queue-contract-ok: the panic wipe and the app exit go on only when the
        // radio is off and the earlier callbacks are done.
        bleQueue.sync {
            postSubscribeAnnouncePendingPeripherals.removeAll()
            pendingNotifications.removeAll()
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            radio.stopDutyCycle()
            radio.cancelFragmentScanPauses()
            if let central = centralManager, central.state == .poweredOn {
                if central.isScanning {
                    central.stopScan()
                }
                for state in linkStateStore.peripheralStates {
                    _ = radio.cancelPeripheralConnection(state.peripheral, using: central, expected: true)
                }
            }
            if let peripheral = peripheralManager, peripheral.state == .poweredOn, peripheral.isAdvertising {
                peripheral.stopAdvertising()
            }
        }
    }

    private func resetTransientBuffersAndRadioLocked() {
        dispatchPrecondition(condition: .onQueue(bleQueue))
        pendingPeripheralWrites.removeAll()
        pendingNotifications.removeAll()
        pendingWriteBuffers.removeAll()
        postSubscribeAnnouncePendingPeripherals.removeAll()
        serviceDiscoveryRetryCounts.removeAll()
        subscriptionAnnounceLimiter.removeAll()
        notificationBackpressureLogCount = 0
        radio.reset()
    }

    func clearPendingBuffersAndRadioForPanic() {
        // queue-contract-ok: the panic wipe must not go on while packets of
        // the old identity are still in these buffers.
        bleQueue.sync {
            resetTransientBuffersAndRadioLocked()
        }
    }

    func clearEmergencyPhysicalState() {
        // queue-contract-ok: the panic wipe goes on only when no old link is
        // left in the store.
        bleQueue.sync {
            linkStateStore.clearAll()
            resetTransientBuffersAndRadioLocked()
        }
    }

    /// Flushes buffered link traffic and drops our central-role connections
    /// after the local cryptographic identity changed. The settings screen
    /// starts a reload on the main thread, so this does not wait for
    /// `bleQueue`: CoreBluetooth can block it for 10 seconds or more. The queue
    /// is serial, so the reset still runs before the forced announce of the
    /// new identity is written.
    func resetForIdentityRotation() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.pendingPeripheralWrites.removeAll()
            self.pendingNotifications.removeAll()
            self.pendingWriteBuffers.removeAll()
            self.subscriptionAnnounceLimiter.removeAll()
            // Reset the radio before the cancels: the reset also drops the
            // peripheral handles that a cancel keeps until its disconnect.
            self.radio.reset()
            for state in self.linkStateStore.peripheralStates {
                self.cancelPeripheralConnectionIfPoweredOn(state.peripheral, expected: true)
            }
            self.linkStateStore.clearPeripherals()
            // Central-role peripheral connections were cancelled above, while
            // remote centrals subscribed to our still-published characteristic
            // stay physically subscribed across key rotation and must remain
            // reachable for the forced rotation announce and subsequent traffic.
            if !Self.shouldPreserveSubscribedCentralsOnIdentityReload(
                hasPublishedCharacteristic: self.characteristic != nil,
                isPanicSuspended: self.isPanicSuspended
            ) {
                self.linkStateStore.clearCentrals()
            }
            if !self.isPanicSuspended {
                self.radio.startScanning()
            }
        }
    }

    func handlePowerStateChange() {
        bleQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            let peerSummary = self.delegate?.linkLayerPeerSummary() ?? (connected: 0, known: 0, isEmpty: true)
            self.radio.updateScanningDutyCycle(connectedCount: peerSummary.connected)
            let isIdle = self.isCompletelyIdle(
                hasActiveLinks: self.linkStateStore.hasActiveLinks,
                hasNoPeers: peerSummary.isEmpty
            )
            self.updateMaintenanceCadence(isIdle: isIdle)
        }
    }

    #if os(iOS)
    /// Prepares for OS background termination on iOS WITHOUT cancelling
    /// CoreBluetooth scans, advertising, or pending connections so iOS
    /// preserves state restoration and relaunches the app when peers appear.
    func prepareForSystemTerminationPreservingRestoration() {
        backgroundWakeCoordinator.endWakeWindow()
        // queue-contract-ok: iOS can end the process soon after this returns,
        // so an async block might never run.
        bleQueue.sync {
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            radio.stopDutyCycle()
            radio.cancelFragmentScanPauses()
            if !isPanicSuspended {
                radio.startScanning()
                ensurePeripheralAdvertisingIfPoweredOn()
            }
        }
    }

    func handleAppDidBecomeActive() {
        backgroundWakeCoordinator.endWakeWindow()
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.radio.restartScanning()
            self.ensurePeripheralAdvertisingIfPoweredOn()
            self.radio.cancelStalePendingConnects()
            self.updateMaintenanceCadence(isIdle: false)
        }
    }

    func handleAppDidEnterBackground() {
        backgroundWakeCoordinator.extendWakeWindow(
            reason: "enter-background",
            duration: TransportConfig.bleBackgroundPrepLeaseSeconds
        )
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.radio.cancelFragmentScanPauses()
            self.radio.stopDutyCycle()
            self.radio.pruneExpiredPendingConnects()
            self.radio.restartScanning()
            self.ensurePeripheralAdvertisingIfPoweredOn()
            self.radio.armPendingBackgroundConnects(runSynchronouslyIfOnQueue: true)
            let hasNoPeers = self.delegate?.linkLayerPeerSummary().isEmpty ?? true
            let isIdle = self.isCompletelyIdle(
                hasActiveLinks: self.linkStateStore.hasActiveLinks,
                hasNoPeers: hasNoPeers
            )
            self.updateMaintenanceCadence(isIdle: isIdle)
        }
    }
    #endif

    func performBackgroundMeshHealthRefresh() {
        guard !isPanicSuspended else { return }
        initializeBluetoothManagersIfNeeded()
        extendBackgroundWakeIfNeeded(reason: "bg-refresh")
        bleQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            self.radio.cancelFragmentScanPauses()
            self.radio.stopDutyCycle()
            self.radio.pruneExpiredPendingConnects()
            if let central = self.centralManager, central.state == .poweredOn {
                self.radio.reconcileRestoredPendingConnects()
                self.adoptOSConnectedPeripherals(using: central)
                // Synchronously restart scanning to clear CoreBluetooth's
                // background duplicate-suppression filter (`AllowDuplicates:
                // false`) so stationary nearby peers are rediscovered.
                self.radio.restartScanning()
                #if os(iOS)
                if !self.isAppActive {
                    self.radio.armPendingBackgroundConnects(runSynchronouslyIfOnQueue: true)
                }
                #endif
            }
            self.ensurePeripheralAdvertisingIfPoweredOn()
            self.radio.tryConnectFromQueue()
            self.delegate?.linkLayerDidRequestConnectivityCheck()
            self.drainPendingNotificationsIfPossible()
            self.drainAllPendingWrites()
        }
    }

    // MARK: - Diagnostics

    #if DEBUG
    // periphery:ignore - invoked from BLEService.scheduleBluetoothStatusSample
    func captureBluetoothStatus(context: String) {
        assert(isOnBLEQueue, "captureBluetoothStatus must run on bleQueue")

        let centralState = centralManager?.state ?? .unknown
        let isScanning = centralManager?.isScanning ?? false
        let peripheralState = peripheralManager?.state ?? .unknown
        let isAdvertising = peripheralManager?.isAdvertising ?? false

        let candidateCount = radio.candidateCount
        let peerSummary = delegate?.linkLayerPeerSummary() ?? (connected: 0, known: 0, isEmpty: true)

        #if os(iOS)
        let backgroundSeconds = delegate?.linkLayerCachedBackgroundTimeRemaining() ?? .greatestFiniteMagnitude
        let backgroundDescriptor: String
        if backgroundSeconds == .greatestFiniteMagnitude {
            backgroundDescriptor = " bgRemaining=∞"
        } else {
            backgroundDescriptor = String(format: " bgRemaining=%.1fs", backgroundSeconds)
        }
        let appPhase = isAppActive ? "foreground" : "background"
        #else
        let backgroundDescriptor = ""
        let appPhase = "foreground"
        #endif

        SecureLogger.info(
            "📊 BLE status [\(context)]: phase=\(appPhase) central=\(centralState) scanning=\(isScanning) peripheral=\(peripheralState) advertising=\(isAdvertising) connected=\(peerSummary.connected) known=\(peerSummary.known) candidates=\(candidateCount)\(backgroundDescriptor)",
            category: .ble
        )
    }
    #endif
}

// MARK: - BLERadioControllerDelegate

extension BLELinkLayer: BLERadioControllerDelegate {
    func radioIsPanicSuspended() -> Bool {
        isPanicSuspended
    }

    func radioIsAppActive() -> Bool {
        #if os(iOS)
        return isAppActive
        #else
        return true
        #endif
    }

    func radioTearDownPeripheralLink(_ peripheralID: String) {
        discardPeripheralLinkPhysical(peripheralID)
        emitLinkEvent(.peripheralLinkEnded(peripheralID: peripheralID, runPeerBookkeeping: false))
    }

    func radioDidQueueConnectionCandidate() {
        wakeMaintenanceCadenceIfNeeded()
    }

    func radioAdoptConnectedPeripheral(_ peripheral: CBPeripheral) {
        guard !isPanicSuspended else {
            cancelPeripheralConnectionIfPoweredOn(peripheral, expected: true)
            return
        }
        let peripheralID = peripheral.identifier.uuidString
        if let existing = linkStateStore.state(forPeripheralID: peripheralID), existing.isConnected {
            return
        }
        extendBackgroundWakeIfNeeded(reason: "adopt-connected")
        peripheral.delegate = self
        linkStateStore.markConnected(peripheral)
        radio.updateScanOptionsIfNeeded()
        wakeMaintenanceCadenceIfNeeded()
        serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)
        radio.recordConnectionSuccess(peripheralID: peripheralID)
        SecureLogger.info("♻️ Adopted already-connected peripheral link=p:\(peripheralID.prefix(8))…", category: .ble)
        peripheral.discoverServices([BLEService.serviceUUID])
    }

    /// bleQueue half of a peripheral-link teardown: the link's write
    /// backpressure and its physical link-state entry. Identity retirement
    /// rides the link-event port to the engine.
    func discardPeripheralLinkPhysical(_ peripheralID: String) {
        pendingPeripheralWrites.discardAll(for: peripheralID)
        linkStateStore.removePeripheral(peripheralID)
    }
}
