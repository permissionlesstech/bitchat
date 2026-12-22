import BitLogger
@preconcurrency import CoreBluetooth
import Foundation

/// The radio's contact points back into the transport. All calls arrive on
/// bleQueue.
protocol BLERadioControllerDelegate: AnyObject {
    /// Whether a panic wipe has quiesced the radio.
    func radioIsPanicSuspended() -> Bool
    /// iOS app-active snapshot (drives allow-duplicates scanning and
    /// background connect deferral); always true on macOS.
    func radioIsAppActive() -> Bool
    /// A connect attempt died (timeout or foreground stale-reclaim): retire
    /// the link's transport bookkeeping — write buffers, link-auth proof,
    /// reconnect epoch, and the link-state entry itself.
    func radioTearDownPeripheralLink(_ peripheralID: String)
    /// A discovery entered the connection candidate queue; wake maintenance
    /// from idle cadence so the first weak peer is drained promptly.
    func radioDidQueueConnectionCandidate()
    /// Adopts an OS-level already-connected peripheral that has no local
    /// `linkStateStore` entry yet (e.g. discovered or retrieved post-restore).
    func radioAdoptConnectedPeripheral(_ peripheral: CBPeripheral)
}

/// bleQueue-confined owner of the central-role radio policy: discovery
/// admission, the connection budget and queue, connect timeouts,
/// wake-on-proximity background connects, scan duty-cycling, RSSI
/// adaptation, and the advertising payload.
///
/// First slice of the link layer (docs/BLE-ARCHITECTURE-V3.md): this type
/// makes no peer decisions and owns no bindings or security state — it
/// shares the bleQueue-confined link-state store for admission reads and
/// asks its delegate to tear down transport bookkeeping when an attempt
/// dies.
final class BLERadioController: @unchecked Sendable {
    weak var delegate: BLERadioControllerDelegate?
    /// The transport is every peripheral's CBPeripheralDelegate; connects
    /// initiated here must point new peripherals at it.
    weak var peripheralDelegate: CBPeripheralDelegate?
    /// Attached when the transport creates (or restores) its managers.
    weak var central: CBCentralManager?

    private let queue: DispatchQueue
    private let linkStateStore: BLELinkStateStore
    private let recentTraffic: BLERecentTrafficMonitor

    // Connection budget & scheduling (central role)
    private var scheduler = BLEConnectionScheduler<CBPeripheral>()
    // Recently seen confirmed BitChat peripherals retained for background
    // wake-on-proximity connects (never polluted with overflow-area collisions).
    private let recentPeripheralCache = BLERecentPeripheralCache<CBPeripheral>()
    // Peripherals confirmed to advertise the BitChat GATT service in this
    // process (bounded, bleQueue-confined).
    private var verifiedBitChatPeripheralIDs: Set<String> = []
    private static let maxVerifiedBitChatPeripheralIDs = 256
    // Peripherals recently discovered (e.g. via Apple overflow-area bitmask
    // hash collision) that exposed NO BitChat GATT service. Briefly suppressed
    // so we don't repeatedly wake/connect/occupy slots on unrelated phones.
    private var nonBitChatPeripheralIDs: [String: Date] = [:]
    private static let nonBitChatSuppressionSeconds: TimeInterval = 10 * 60
    private static let maxTrackedNonBitChatPeripheralIDs = 256

    // Adaptive scanning duty-cycle
    private var scanDutyTimer: DispatchSourceTimer?
    private var dutyResumeWorkItem: DispatchWorkItem?
    private var dutyOnDuration: TimeInterval = TransportConfig.bleDutyOnDuration
    private var dutyOffDuration: TimeInterval = TransportConfig.bleDutyOffDuration
    private var dutyActive: Bool = false
    private var lastScanAllowDuplicates: Bool?
    private var fragmentScanPauses = BLEFragmentScanPauseTracker<UUID, DispatchWorkItem>()
    private var queueRetryWorkItem: DispatchWorkItem?
    private var queueRetryDeadline: DispatchTime?
    // Stale/preempted/expired pending connects explicitly cancelled by policy;
    // CoreBluetooth still delivers `didFailToConnect` ("Device is invalid") for
    // each one, so track them briefly to avoid false failure penalties/error logs.
    private var expectedCancelledConnects: [String: Date] = [:]
    // Retain CBPeripheral instances while an async `cancelPeripheralConnection`
    // is in flight so CoreBluetooth finishes cancelling with bluetoothd before
    // the handle deallocates (released in didDisconnect / didFailToConnect or
    // after a short safety TTL).
    private var cancellingPeripherals: [String: (peripheral: CBPeripheral, cancelledAt: Date)] = [:]
    private static let cancellingPeripheralRetentionSeconds: TimeInterval = 15.0
    private static let maxRetainedCancellingPeripherals = 128
    private var lastContinuousFilterRefreshAt: Date?
    private static let continuousScanFilterRefreshInterval: TimeInterval = 30.0

    init(
        queue: DispatchQueue,
        linkStateStore: BLELinkStateStore,
        recentTraffic: BLERecentTrafficMonitor
    ) {
        self.queue = queue
        self.linkStateStore = linkStateStore
        self.recentTraffic = recentTraffic
    }

    deinit {
        dutyResumeWorkItem?.cancel()
        scanDutyTimer?.cancel()
        for handle in fragmentScanPauses.cancelAll() {
            handle.cancel()
        }
    }

    // MARK: - Advertising

    static func advertisementData() -> [String: Any] {
        // No Local Name for privacy.
        [CBAdvertisementDataServiceUUIDsKey: [BLEService.serviceUUID]]
    }

    // MARK: - Scanning

    /// Allow duplicate discovery callbacks only while foregrounded, not in Low
    /// Power Mode, and solo (`connectedOrConnectingCount == 0`). Once at least
    /// one peer is connecting or connected, CoreBluetooth hardware-coalesces
    /// beacons from already-seen peers (`AllowDuplicates: false`), avoiding
    /// 30-60 Hz bluetoothd XPC / RunningBoard assertion wakeups while still
    /// delivering new passersby immediately and resetting the filter on
    /// disconnects, duty-cycle ON windows, and periodic continuous refreshes.
    static func shouldAllowDuplicateDiscoveries(
        appIsActive: Bool,
        lowPowerMode: Bool,
        connectedOrConnectingCount: Int
    ) -> Bool {
        appIsActive && !lowPowerMode && connectedOrConnectingCount == 0
    }

    private var desiredAllowDuplicates: Bool {
        Self.shouldAllowDuplicateDiscoveries(
            appIsActive: delegate?.radioIsAppActive() ?? true,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            connectedOrConnectingCount: linkStateStore.connectedOrConnectingPeripheralCount
        )
    }

    func updateScanOptionsIfNeeded() {
        ensureScanningWithCurrentOptions()
    }

    func startScanning() {
        guard !fragmentScanPauses.isPaused,
              delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn,
              !central.isScanning else { return }

        let allowDuplicates = desiredAllowDuplicates
        lastScanAllowDuplicates = allowDuplicates
        central.scanForPeripherals(
            withServices: [BLEService.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
        )
    }

    /// Stops any active scan and restarts it synchronously with current options
    /// on `bleQueue`. Avoiding an `asyncAfter` gap between `stopScan()` and
    /// `scanForPeripherals(...)` ensures iOS can never suspend the app with
    /// scanning stopped (which would also disable CoreBluetooth state restoration).
    func restartScanning() {
        guard !fragmentScanPauses.isPaused,
              delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn else { return }
        if central.isScanning {
            central.stopScan()
        }
        lastScanAllowDuplicates = nil
        startScanning()
    }

    /// Ensures scanning is active with up-to-date options (e.g. if Low Power
    /// Mode toggled while a scan was already running).
    private func ensureScanningWithCurrentOptions() {
        guard !fragmentScanPauses.isPaused,
              delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn else { return }
        let desired = desiredAllowDuplicates
        if central.isScanning {
            guard lastScanAllowDuplicates != desired else { return }
            central.stopScan()
            lastScanAllowDuplicates = nil
        }
        startScanning()
    }

    func beginFragmentScanPause(token: UUID, duration: TimeInterval) {
        guard delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn,
              central.isScanning || scanDutyTimer != nil || fragmentScanPauses.isPaused else { return }
        if central.isScanning {
            central.stopScan()
            lastScanAllowDuplicates = nil
        }
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.fragmentScanPauses.timeoutFired(token: token) {
                self.resumeScanningAfterFragmentPauseIfAllowed()
            }
        }
        let transition = fragmentScanPauses.begin(token: token, timeoutHandle: timeoutWork)
        transition.replacedHandle?.cancel()
        queue.asyncAfter(deadline: .now() + duration, execute: timeoutWork)
    }

    func endFragmentScanPause(token: UUID) {
        let result = fragmentScanPauses.end(token: token)
        result.removedHandle?.cancel()
        if result.shouldResumeScanning {
            resumeScanningAfterFragmentPauseIfAllowed()
        }
    }

    func cancelFragmentScanPauses() {
        for handle in fragmentScanPauses.cancelAll() {
            handle.cancel()
        }
    }

    private func resumeScanningAfterFragmentPauseIfAllowed() {
        guard !fragmentScanPauses.isPaused else { return }
        if scanDutyTimer != nil && !dutyActive {
            return
        }
        startScanning()
    }

    func updateScanningDutyCycle(connectedCount: Int) {
        guard let central, central.state == .poweredOn else { return }
        // Duty cycle only when the app is active and at least one peer is
        // connected (or in Low Power Mode); force full-time scanning during
        // active traffic bursts.
        let hasRecentTraffic = recentTraffic.hasTraffic(
            within: TransportConfig.bleRecentTrafficForceScanSeconds,
            now: Date()
        )
        let scanPlan = BLEScanDutyPolicy.plan(
            appIsActive: delegate?.radioIsAppActive() ?? true,
            connectedCount: connectedCount,
            hasRecentTraffic: hasRecentTraffic,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )

        switch scanPlan {
        case .dutyCycle(let onDuration, let offDuration):
            let durationsChanged = dutyOnDuration != onDuration || dutyOffDuration != offDuration
            dutyOnDuration = onDuration
            dutyOffDuration = offDuration

            if scanDutyTimer == nil {
                // Start with scanning ON; turn OFF after onDuration.
                let t = DispatchSource.makeTimerSource(queue: queue)
                ensureScanningWithCurrentOptions()
                dutyActive = true
                // 1s leeway allows OS timer coalescing and reduces idle CPU wakeups.
                t.schedule(deadline: .now() + dutyOnDuration, repeating: dutyOnDuration + dutyOffDuration, leeway: .seconds(1))
                t.setEventHandler { [weak self] in
                    guard let self, let c = self.central else { return }
                    if self.dutyActive {
                        if c.state == .poweredOn && c.isScanning {
                            c.stopScan()
                            self.lastScanAllowDuplicates = nil
                        }
                        self.dutyActive = false
                        self.dutyResumeWorkItem?.cancel()
                        let resumeWork = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            self.dutyResumeWorkItem = nil
                            guard self.scanDutyTimer != nil,
                                  self.delegate?.radioIsPanicSuspended() == false else { return }
                            if self.central?.state == .poweredOn { self.startScanning() }
                            self.dutyActive = true
                        }
                        self.dutyResumeWorkItem = resumeWork
                        self.queue.asyncAfter(deadline: .now() + self.dutyOffDuration, execute: resumeWork)
                    }
                }
                t.resume()
                scanDutyTimer = t
            } else if durationsChanged {
                dutyResumeWorkItem?.cancel()
                dutyResumeWorkItem = nil
                scanDutyTimer?.schedule(deadline: .now() + dutyOnDuration, repeating: dutyOnDuration + dutyOffDuration, leeway: .seconds(1))
                ensureScanningWithCurrentOptions()
                dutyActive = true
            } else if dutyActive {
                ensureScanningWithCurrentOptions()
            }
        case .continuous:
            // Cancel duty cycle and ensure scanning is ON with current options.
            stopDutyCycle()
            let now = Date()
            if central.isScanning,
               lastScanAllowDuplicates == false,
               desiredAllowDuplicates == false,
               !fragmentScanPauses.isPaused,
               delegate?.radioIsPanicSuspended() == false,
               linkStateStore.connectedOrConnectingPeripheralCount < TransportConfig.bleMaxCentralLinks {
                if let lastRefresh = lastContinuousFilterRefreshAt {
                    if now.timeIntervalSince(lastRefresh) >= Self.continuousScanFilterRefreshInterval {
                        lastContinuousFilterRefreshAt = now
                        restartScanning()
                    }
                } else {
                    lastContinuousFilterRefreshAt = now
                }
            } else {
                lastContinuousFilterRefreshAt = nil
                ensureScanningWithCurrentOptions()
            }
        }
    }

    func stopDutyCycle() {
        dutyResumeWorkItem?.cancel()
        dutyResumeWorkItem = nil
        scanDutyTimer?.cancel()
        scanDutyTimer = nil
        dutyActive = false
    }

    func updateRSSIThreshold(connectedCount: Int) {
        scheduler.updateRSSIThreshold(
            connectedCount: connectedCount,
            connectedOrConnectingLinkCount: linkStateStore.connectedOrConnectingPeripheralCount,
            now: ContinuousClock.now
        )
    }

    // MARK: - Discovery & connection budget

    @discardableResult
    func handleDiscovery(
        _ peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) -> Bool {
        guard delegate?.radioIsPanicSuspended() == false, let central else { return false }
        let now = Date()
        let instant = ContinuousClock.now
        let peripheralID = peripheral.identifier.uuidString
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? (peripheralID.prefix(6) + "…")
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? true
        let isBackground = (delegate?.radioIsAppActive() ?? true) == false

        // Skip peripherals recently confirmed to be non-BitChat overflow-area
        // hash collisions so they can't churn connects or consume slots.
        if isKnownNonBitChatPeripheral(peripheralID, now: now) {
            return false
        }

        // If this peripheral was already confirmed as BitChat, refresh its
        // wake-on-proximity recency timestamp. Unverified discoveries wait
        // until GATT service discovery confirms the BitChat service so
        // overflow-area collisions never pollute the pending-connect cache.
        if isConnectable && verifiedBitChatPeripheralIDs.contains(peripheralID) {
            recentPeripheralCache.record(peripheral, peripheralID: peripheralID, at: now)
        }

        if isBackground {
            // Reclaim any expired pending connects (past the 15-min RPA window)
            // before evaluating admission.
            pruneExpiredPendingConnects(now: now)
        }

        let existingState = linkStateStore.state(forPeripheralID: peripheralID).map(BLEExistingConnectionState.init)

        // If CoreBluetooth reports this peripheral is already connected at the
        // OS level yet we have no link entry (e.g. post-restore race), adopt it
        // directly instead of cancelling a working link.
        if existingState == nil && peripheral.state == .connected {
            delegate?.radioAdoptConnectedPeripheral(peripheral)
            return true
        }

        let candidate = BLEConnectionCandidate(
            peripheral: peripheral,
            peripheralID: peripheralID,
            rssi: rssi.intValue,
            name: String(advertisedName),
            isConnectable: isConnectable,
            discoveredAt: instant
        )

        // When all central slots are occupied, only preempt a speculative or
        // restored background pending connect after confirming the incoming
        // discovery passes every admission gate (including the post-eviction
        // fringe-slot budget, RSSI, connect rate limit, existing-link state,
        // and timeout/disconnect suppression) so freeing a slot actually results
        // in an immediate connection. Active live connection attempts are never
        // evicted here.
        let currentTotalCount = linkStateStore.connectedOrConnectingPeripheralCount
        if currentTotalCount >= TransportConfig.bleMaxCentralLinks,
           let victim = linkStateStore.oldestEvictablePendingConnect(excluding: peripheralID) {
            let currentFringeCount = linkStateStore.fringeLinkCount
            if scheduler.canConnectImmediatelyIfSlotAvailable(
                candidate,
                connectedOrConnectingCountAfterEviction: max(0, currentTotalCount - 1),
                fringeLinkCountAfterEviction: max(0, currentFringeCount - (victim.isFringeLink ? 1 : 0)),
                existingState: existingState,
                peripheralState: peripheral.state.connectionSchedulerState,
                now: instant,
                isBackground: isBackground
            ) {
                _ = evictOldestPendingConnectForLiveDiscovery(excluding: peripheralID, now: now)
            }
        }

        switch scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: linkStateStore.connectedOrConnectingPeripheralCount,
            fringeLinkCount: linkStateStore.fringeLinkCount,
            existingState: existingState,
            peripheralState: peripheral.state.connectionSchedulerState,
            now: instant,
            isBackground: isBackground
        ) {
        case .ignore:
            return false
        case .queued:
            delegate?.radioDidQueueConnectionCandidate()
            return true
        case .scheduleRetry(let delay):
            scheduleQueueConnectRetry(after: delay)
            return true
        case .cancelStaleConnection:
            _ = cancelPeripheralConnection(peripheral, using: central, expected: true, now: now)
            if isBackground {
                // In background, CoreBluetooth won't re-deliver `didDiscover`
                // for this RPA. Queue a quick reconnect after cancelling the
                // stale CoreBluetooth `.connecting` handle so the encounter
                // isn't lost.
                scheduler.enqueue(candidate)
                scheduleQueueConnectRetry(after: 0.2)
            }
            return true
        case .connectNow:
            beginCentralConnection(candidate, using: central, logPrefix: "📱 Connect")
            return true
        }
    }

    /// Initiates a central connection to a peripheral already connected at the
    /// OS level (e.g. from `retrieveConnectedPeripherals` or iOS
    /// `connectionEventDidOccur`). Must run on `bleQueue`.
    func connectToSystemConnectedPeripheral(_ peripheral: CBPeripheral) {
        guard delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn else { return }
        let now = Date()
        let instant = ContinuousClock.now
        let peripheralID = peripheral.identifier.uuidString
        guard !isKnownNonBitChatPeripheral(peripheralID, now: now),
              !scheduler.isInRedundantLinkCooldown(peripheralID: peripheralID, now: instant) else {
            return
        }
        if let existing = linkStateStore.state(forPeripheralID: peripheralID),
           existing.isConnected || existing.isConnecting {
            return
        }
        if peripheral.state == .connected {
            delegate?.radioAdoptConnectedPeripheral(peripheral)
            return
        }
        pruneExpiredPendingConnects(now: now)
        if linkStateStore.connectedOrConnectingPeripheralCount >= TransportConfig.bleMaxCentralLinks {
            guard evictOldestPendingConnectForLiveDiscovery(excluding: peripheralID, now: now) else {
                return
            }
        }
        let candidate = BLEConnectionCandidate(
            peripheral: peripheral,
            peripheralID: peripheralID,
            rssi: -50,
            name: peripheral.name ?? (String(peripheralID.prefix(6)) + "…"),
            isConnectable: true,
            discoveredAt: instant
        )
        beginCentralConnection(candidate, using: central, logPrefix: "🔗 System-connected")
    }

    func tryConnectFromQueue() {
        guard delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn else { return }

        let isBackground = (delegate?.radioIsAppActive() ?? true) == false
        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: linkStateStore.connectedOrConnectingPeripheralCount,
            fringeLinkCount: linkStateStore.fringeLinkCount,
            isAlreadyConnectingOrConnected: { [linkStateStore] peripheralID in
                let state = linkStateStore.state(forPeripheralID: peripheralID)
                return state?.isConnected == true || state?.isConnecting == true
            },
            now: ContinuousClock.now,
            isBackground: isBackground
        )

        switch decision {
        case .none:
            return
        case .retryAfter(let delay):
            scheduleQueueConnectRetry(after: delay)
        case .connect(let candidate):
            beginCentralConnection(candidate, using: central, logPrefix: "⏩ Queue connect")
            // If more slots and eligible queued candidates remain after starting
            // this connection, schedule a single shared retry for the next
            // rate-limit window instead of waiting on redundant per-discovery timers.
            if let retryDelay = scheduler.rateLimitRetryDelay(now: ContinuousClock.now),
               scheduler.hasEligibleQueuedCandidate(
                   connectedOrConnectingCount: linkStateStore.connectedOrConnectingPeripheralCount,
                   fringeLinkCount: linkStateStore.fringeLinkCount,
                   isBackground: isBackground
               ) {
                scheduleQueueConnectRetry(after: retryDelay)
            }
        }
    }

    private func scheduleQueueConnectRetry(after delay: TimeInterval) {
        let clampedDelay = max(0, delay)
        let target = DispatchTime.now() + clampedDelay
        if queueRetryWorkItem != nil,
           let existing = queueRetryDeadline,
           existing <= target {
            return
        }
        queueRetryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queueRetryWorkItem = nil
            self.queueRetryDeadline = nil
            self.tryConnectFromQueue()
        }
        queueRetryWorkItem = work
        queueRetryDeadline = target
        queue.asyncAfter(deadline: target, execute: work)
    }

    private func cancelScheduledQueueConnectRetry() {
        queueRetryWorkItem?.cancel()
        queueRetryWorkItem = nil
        queueRetryDeadline = nil
    }

    private func beginCentralConnection(
        _ candidate: BLEConnectionCandidate<CBPeripheral>,
        using central: CBCentralManager,
        logPrefix: String
    ) {
        guard delegate?.radioIsPanicSuspended() == false else { return }
        let peripheral = candidate.peripheral
        let peripheralID = candidate.peripheralID
        linkStateStore.beginConnecting(
            to: peripheral,
            at: ContinuousClock.now,
            isFringeLink: scheduler.isFringeCandidate(rssi: candidate.rssi)
        )
        peripheral.delegate = peripheralDelegate
        // No CBConnectPeripheralOptionNotifyOn* keys. Those options are what
        // makes iOS raise the lock-screen "accessory would like to open
        // bitchat" prompt, and accepting it names the app.
        central.connect(peripheral, options: nil)
        scheduler.recordConnectionAttempt(at: ContinuousClock.now)
        SecureLogger.debug("\(logPrefix): \(candidate.name) [RSSI:\(candidate.rssi)]", category: .ble)

        queue.asyncAfter(deadline: .now() + TransportConfig.bleConnectTimeoutSeconds) { [weak self] in
            guard let self,
                  let state = self.linkStateStore.state(forPeripheralID: peripheralID),
                  state.isConnecting && !state.isConnected else { return }

            guard peripheral.state != .connected else {
                SecureLogger.debug("⏱️ Timeout fired but peripheral already connected: \(candidate.name)", category: .ble)
                return
            }

            if self.delegate?.radioIsAppActive() == false {
                let now = Date()
                if self.verifiedBitChatPeripheralIDs.contains(peripheralID) {
                    // Verified BitChat peer in background: convert to a tracked
                    // wake-on-proximity pending connect bounded by the RPA
                    // rotation window and preemptible by any live discovery.
                    self.linkStateStore.updatePeripheral(peripheralID) {
                        $0.isBackgroundPendingConnect = true
                        $0.pendingArmedAt = now
                        $0.lastConnectionAttempt = nil
                    }
                    SecureLogger.info("🌙 Connect timeout deferred while backgrounded for verified peer, left pending (RPA-bounded): \(candidate.name)", category: .ble)
                    return
                }

                // Unverified peripheral (could be a slow background peer OR an
                // Apple overflow-area bitmask collision with a non-bitchat
                // phone). Allow a longer background connect window before
                // cancelling so slow locked peers can still finish connecting
                // without letting ghosts pin central slots forever.
                let remaining = max(
                    0.5,
                    TransportConfig.bleBackgroundUnverifiedConnectTimeoutSeconds - TransportConfig.bleConnectTimeoutSeconds
                )
                self.queue.asyncAfter(deadline: .now() + remaining) { [weak self] in
                    guard let self,
                          let current = self.linkStateStore.state(forPeripheralID: peripheralID),
                          current.isConnecting && !current.isConnected,
                          peripheral.state != .connected else { return }
                    SecureLogger.debug("🌙 Background unverified connect timed out, freeing slot: \(candidate.name)", category: .ble)
                    let now = Date()
                    _ = self.cancelPeripheralConnection(peripheral, using: central, expected: true, now: now)
                    self.delegate?.radioTearDownPeripheralLink(peripheralID)
                    self.scheduler.recordConnectionTimeout(peripheralID: peripheralID, at: ContinuousClock.now)
                    self.tryConnectFromQueue()
                }
                return
            }

            SecureLogger.debug("⏱️ Timeout: \(candidate.name)", category: .ble)
            let now = Date()
            _ = self.cancelPeripheralConnection(peripheral, using: central, expected: false, now: now)
            self.delegate?.radioTearDownPeripheralLink(peripheralID)
            self.scheduler.recordConnectionTimeout(peripheralID: peripheralID, at: ContinuousClock.now)
            self.tryConnectFromQueue()
        }
    }

    // MARK: - Scheduler bookkeeping (called from the transport's delegates)

    var candidateCount: Int { scheduler.candidateCount }

    func recordConnectionSuccess(peripheralID: String) {
        scheduler.recordConnectionSuccess(peripheralID: peripheralID)
    }

    func recordConnectionFailure(peripheralID: String) {
        scheduler.recordConnectionFailure(peripheralID: peripheralID, at: ContinuousClock.now)
    }

    func recordDisconnectError(peripheralID: String) {
        scheduler.recordDisconnectError(peripheralID: peripheralID, at: ContinuousClock.now)
    }

    func recordRedundantLinkRetirement(peripheralID: String) {
        scheduler.recordRedundantLinkRetirement(peripheralID: peripheralID, at: ContinuousClock.now)
    }

    func recordRecentPeripheral(_ peripheral: CBPeripheral, peripheralID: String, at date: Date) {
        recentPeripheralCache.record(peripheral, peripheralID: peripheralID, at: date)
    }

    func markVerifiedBitChatPeripheral(_ peripheral: CBPeripheral, at date: Date = Date()) {
        let peripheralID = peripheral.identifier.uuidString
        nonBitChatPeripheralIDs.removeValue(forKey: peripheralID)
        if verifiedBitChatPeripheralIDs.count >= Self.maxVerifiedBitChatPeripheralIDs,
           !verifiedBitChatPeripheralIDs.contains(peripheralID) {
            verifiedBitChatPeripheralIDs.removeAll(keepingCapacity: true)
        }
        verifiedBitChatPeripheralIDs.insert(peripheralID)
        recentPeripheralCache.record(peripheral, peripheralID: peripheralID, at: date)
    }

    func markNonBitChatPeripheral(peripheralID: String, at date: Date = Date()) {
        verifiedBitChatPeripheralIDs.remove(peripheralID)
        recentPeripheralCache.remove(peripheralID: peripheralID)
        if nonBitChatPeripheralIDs.count >= Self.maxTrackedNonBitChatPeripheralIDs,
           let oldestKey = nonBitChatPeripheralIDs.min(by: { $0.value < $1.value })?.key {
            nonBitChatPeripheralIDs.removeValue(forKey: oldestKey)
        }
        nonBitChatPeripheralIDs[peripheralID] = date
    }

    func isVerifiedBitChatPeripheral(_ peripheralID: String) -> Bool {
        verifiedBitChatPeripheralIDs.contains(peripheralID)
    }

    func isKnownNonBitChatPeripheral(_ peripheralID: String, now: Date = Date()) -> Bool {
        guard let rejectedAt = nonBitChatPeripheralIDs[peripheralID] else { return false }
        if now.timeIntervalSince(rejectedAt) >= Self.nonBitChatSuppressionSeconds {
            nonBitChatPeripheralIDs.removeValue(forKey: peripheralID)
            return false
        }
        return true
    }

    func pruneConnectionTimeouts(olderThan window: TimeInterval) {
        scheduler.pruneConnectionTimeouts(olderThan: window, now: ContinuousClock.now)
        let now = Date()
        nonBitChatPeripheralIDs = nonBitChatPeripheralIDs.filter {
            now.timeIntervalSince($0.value) < Self.nonBitChatSuppressionSeconds
        }
    }

    /// Issues `cancelPeripheralConnection` only when `central` is `.poweredOn`,
    /// retaining the `CBPeripheral` handle until CoreBluetooth delivers
    /// `didDisconnectPeripheral` / `didFailToConnect` (or a brief safety TTL)
    /// so `bluetoothd` completes the async cancel before the handle deallocates.
    @discardableResult
    func cancelPeripheralConnection(
        _ peripheral: CBPeripheral,
        using central: CBCentralManager,
        expected: Bool,
        now: Date = Date()
    ) -> Bool {
        guard central.state == .poweredOn else { return false }
        let peripheralID = peripheral.identifier.uuidString
        pruneCancellingPeripherals(now: now)
        if cancellingPeripherals.count >= Self.maxRetainedCancellingPeripherals,
           cancellingPeripherals[peripheralID] == nil,
           let oldest = cancellingPeripherals.min(by: { $0.value.cancelledAt < $1.value.cancelledAt })?.key {
            cancellingPeripherals.removeValue(forKey: oldest)
        }
        cancellingPeripherals[peripheralID] = (peripheral, now)
        if expected {
            expectedCancelledConnects[peripheralID] = now
        }
        central.cancelPeripheralConnection(peripheral)
        return true
    }

    func notePeripheralConnectionEnded(peripheralID: String) {
        cancellingPeripherals.removeValue(forKey: peripheralID)
    }

    private func pruneCancellingPeripherals(now: Date) {
        guard !cancellingPeripherals.isEmpty else { return }
        cancellingPeripherals = cancellingPeripherals.filter {
            now.timeIntervalSince($0.value.cancelledAt) < Self.cancellingPeripheralRetentionSeconds
        }
    }

    /// Cancels background pending connects older than the BLE RPA rotation
    /// window so dead rotated-away addresses cannot saturate central slots
    /// while the device sits at rest. Must run on `bleQueue`.
    @discardableResult
    func pruneExpiredPendingConnects(now: Date = Date()) -> Int {
        guard let central, central.state == .poweredOn else { return 0 }
        let attemptNow = ContinuousClock.now
        var pruned = 0
        for state in linkStateStore.peripheralStates where state.isConnecting && !state.isConnected {
            let peripheralID = state.peripheral.identifier.uuidString
            let isExpired: Bool
            if state.isBackgroundPendingConnect {
                if let armedAt = state.pendingArmedAt {
                    isExpired = now.timeIntervalSince(armedAt) > TransportConfig.bleBackgroundPendingConnectMaxAgeSeconds
                } else {
                    // Restored from a prior process: capped by reconcileRestoredPendingConnects
                    // and always preemptible on live discovery.
                    isExpired = false
                }
            } else if let startedAt = state.lastConnectionAttempt,
                      delegate?.radioIsAppActive() == false {
                isExpired = startedAt.duration(to: attemptNow) > .seconds(TransportConfig.bleBackgroundUnverifiedConnectTimeoutSeconds)
            } else {
                isExpired = false
            }
            guard isExpired else { continue }
            _ = cancelPeripheralConnection(state.peripheral, using: central, expected: true, now: now)
            delegate?.radioTearDownPeripheralLink(peripheralID)
            pruned += 1
        }
        if pruned > 0 {
            SecureLogger.info("🧹 Pruned \(pruned) expired background pending connect(s)", category: .ble)
        }
        return pruned
    }

    /// Cancels the oldest non-connected pending connect to immediately free a
    /// central slot for a live discovered peripheral. Must run on `bleQueue`.
    @discardableResult
    func evictOldestPendingConnectForLiveDiscovery(
        excluding peripheralID: String,
        now: Date = Date()
    ) -> Bool {
        guard let central,
              central.state == .poweredOn,
              let victim = linkStateStore.oldestEvictablePendingConnect(excluding: peripheralID) else {
            return false
        }
        let victimID = victim.peripheral.identifier.uuidString
        _ = cancelPeripheralConnection(victim.peripheral, using: central, expected: true, now: now)
        delegate?.radioTearDownPeripheralLink(victimID)
        SecureLogger.info("⚡ Preempted stale pending connect \(victimID.prefix(8))… for live discovery \(peripheralID.prefix(8))…", category: .ble)
        return true
    }

    /// Caps restored `.connecting` peripherals after a cold state-restoration
    /// relaunch so live discovery always has free central slots immediately.
    /// Must run on `bleQueue` once `central.state == .poweredOn`.
    @discardableResult
    func reconcileRestoredPendingConnects(now: Date = Date()) -> Int {
        guard let central, central.state == .poweredOn else { return 0 }
        let connectedCount = linkStateStore.connectedPeripheralCount
        let maxAllowedPending = min(
            TransportConfig.bleBackgroundMaxRestoredPendingConnects,
            max(0, TransportConfig.bleMaxCentralLinks - TransportConfig.bleBackgroundPendingConnectSlotReserve - connectedCount)
        )
        let pending = linkStateStore.backgroundPendingConnectStates.sorted { lhs, rhs in
            let lDate = lhs.pendingArmedAt ?? .distantPast
            let rDate = rhs.pendingArmedAt ?? .distantPast
            return lDate < rDate
        }
        let excess = pending.count - maxAllowedPending
        guard excess > 0 else { return 0 }
        var cancelled = 0
        for victim in pending.prefix(excess) {
            let victimID = victim.peripheral.identifier.uuidString
            _ = cancelPeripheralConnection(victim.peripheral, using: central, expected: true, now: now)
            delegate?.radioTearDownPeripheralLink(victimID)
            cancelled += 1
        }
        if cancelled > 0 {
            SecureLogger.info("♻️ Trimmed \(cancelled) excess restored pending connect(s) to preserve discovery slots", category: .ble)
        }
        return cancelled
    }

    /// Panic wipe: drop the candidate queue, backoff state, and RSSI
    /// adaptation with the identity they served.
    func reset() {
        cancelScheduledQueueConnectRetry()
        cancelFragmentScanPauses()
        scheduler.reset()
        verifiedBitChatPeripheralIDs.removeAll()
        nonBitChatPeripheralIDs.removeAll()
        recentPeripheralCache.removeAll()
        expectedCancelledConnects.removeAll()
        cancellingPeripherals.removeAll()
        lastContinuousFilterRefreshAt = nil
    }

    func consumeExpectedCancelledConnect(peripheralID: String, now: Date = Date()) -> Bool {
        expectedCancelledConnects = expectedCancelledConnects.filter {
            now.timeIntervalSince($0.value) < 10.0
        }
        return expectedCancelledConnects.removeValue(forKey: peripheralID) != nil
    }

    #if os(iOS)
    // MARK: - Background wake-on-proximity

    /// Arms a wake-on-proximity pending connect synchronously on `bleQueue` for
    /// a single confirmed BitChat peripheral that just disconnected while
    /// backgrounded. Always preserves `bleBackgroundPendingConnectSlotReserve`
    /// free central slots for live discoveries by evicting an older speculative
    /// pending connect if needed.
    func armPendingBackgroundConnectImmediately(for peripheral: CBPeripheral, now: Date = Date()) {
        guard delegate?.radioIsPanicSuspended() == false,
              let central,
              central.state == .poweredOn else { return }
        let peripheralID = peripheral.identifier.uuidString
        guard verifiedBitChatPeripheralIDs.contains(peripheralID),
              !isKnownNonBitChatPeripheral(peripheralID, now: now),
              !scheduler.isInRedundantLinkCooldown(peripheralID: peripheralID, now: ContinuousClock.now) else {
            return
        }
        if let state = linkStateStore.state(forPeripheralID: peripheralID),
           state.isConnected || state.isConnecting {
            return
        }

        pruneExpiredPendingConnects(now: now)

        let maxAllowedForPending = TransportConfig.bleMaxCentralLinks - TransportConfig.bleBackgroundPendingConnectSlotReserve
        if linkStateStore.connectedOrConnectingPeripheralCount >= maxAllowedForPending {
            if let victim = linkStateStore.oldestEvictablePendingConnect(excluding: peripheralID) {
                let victimID = victim.peripheral.identifier.uuidString
                _ = cancelPeripheralConnection(victim.peripheral, using: central, expected: true, now: now)
                delegate?.radioTearDownPeripheralLink(victimID)
            } else {
                // All non-reserve slots are held by live connected peers; keep
                // the discovery reserve untouched so new passersby can connect.
                return
            }
        }

        linkStateStore.beginBackgroundPendingConnect(to: peripheral, armedAt: now)
        peripheral.delegate = peripheralDelegate
        central.connect(peripheral, options: nil)
        SecureLogger.info("🌙 Armed immediate wake-on-proximity connect for \(peripheralID.prefix(8))…", category: .ble)
    }

    /// Backgrounding hands the spare connection budget (keeping `slotReserve`
    /// free for live background discoveries) to iOS as pending connects against
    /// recently seen confirmed BitChat peers. Must run on `bleQueue` when
    /// called synchronously from background-prep; dispatches onto `queue` if
    /// invoked externally.
    func armPendingBackgroundConnects(
        slotReserve: Int = TransportConfig.bleBackgroundPendingConnectSlotReserve,
        runSynchronouslyIfOnQueue: Bool = false
    ) {
        let work: @Sendable () -> Void = { [weak self] in
            guard let self,
                  self.delegate?.radioIsPanicSuspended() == false,
                  let central = self.central,
                  central.state == .poweredOn else { return }
            let now = Date()
            let instant = ContinuousClock.now
            self.pruneExpiredPendingConnects(now: now)
            let budget = TransportConfig.bleMaxCentralLinks
                - slotReserve
                - self.linkStateStore.connectedOrConnectingPeripheralCount
            let targets = self.recentPeripheralCache.reconnectTargets(now: now, limit: budget) { peripheralID in
                if !self.verifiedBitChatPeripheralIDs.contains(peripheralID) {
                    return true
                }
                if self.scheduler.isInRedundantLinkCooldown(peripheralID: peripheralID, now: instant) {
                    return true
                }
                let state = self.linkStateStore.state(forPeripheralID: peripheralID)
                return state?.isConnected == true || state?.isConnecting == true
            }
            guard !targets.isEmpty else { return }
            for target in targets {
                self.linkStateStore.beginBackgroundPendingConnect(to: target.peripheral, armedAt: now)
                target.peripheral.delegate = self.peripheralDelegate
                central.connect(target.peripheral, options: nil)
            }
            SecureLogger.info("🌙 Armed \(targets.count) pending background connect(s) for wake-on-proximity", category: .ble)
        }
        if runSynchronouslyIfOnQueue {
            work()
        } else {
            queue.async(execute: work)
        }
    }

    /// Foreground restores normal connection management: pending connects
    /// older than the connect timeout (including ones rebuilt by state
    /// restoration after a relaunch) are cancelled so live scanning and the
    /// scheduler take over. Anything still nearby is rediscovered within
    /// seconds by foreground scanning.
    func cancelStalePendingConnects() {
        queue.async { [weak self] in
            self?.cancelStalePendingConnectsSynchronously()
        }
    }

    /// Must run on `bleQueue`. Safely no-ops until `central.state == .poweredOn`
    /// so restored pending connects are never discarded without bluetoothd
    /// receiving the cancel command.
    @discardableResult
    func cancelStalePendingConnectsSynchronously(now: Date = Date()) -> Int {
        guard let central = self.central, central.state == .poweredOn else { return 0 }
        let attemptNow = ContinuousClock.now
        var cancelled = 0
        for state in self.linkStateStore.peripheralStates where state.isConnecting && !state.isConnected {
            let isStale: Bool
            if state.isBackgroundPendingConnect {
                isStale = true
            } else {
                // No attempt stamp marks an indefinite pending connect: always stale.
                isStale = state.lastConnectionAttempt.map {
                    $0.duration(to: attemptNow) > .seconds(TransportConfig.bleConnectTimeoutSeconds)
                } ?? true
            }
            guard isStale else { continue }
            let peripheralID = state.peripheral.identifier.uuidString
            _ = self.cancelPeripheralConnection(state.peripheral, using: central, expected: true, now: now)
            self.delegate?.radioTearDownPeripheralLink(peripheralID)
            cancelled += 1
        }
        if cancelled > 0 {
            SecureLogger.info("🌅 Cancelled \(cancelled) stale pending connect(s) on foreground", category: .ble)
            self.tryConnectFromQueue()
        }
        return cancelled
    }
    #endif
}


// MARK: - Connection scheduling helpers

private extension BLEExistingConnectionState {
    init(_ state: BLEPeripheralLinkState) {
        self.init(
            isConnecting: state.isConnecting,
            isConnected: state.isConnected,
            lastConnectionAttempt: state.lastConnectionAttempt
        )
    }
}

private extension CBPeripheralState {
    var connectionSchedulerState: BLEPeripheralConnectionState {
        switch self {
        case .connected:
            return .connected
        case .connecting:
            return .connecting
        case .disconnected, .disconnecting:
            return .disconnected
        @unknown default:
            return .disconnected
        }
    }
}


// MARK: - Scan Duty Policy

enum BLEScanDutyPlan: Equatable {
    case continuous
    case dutyCycle(onDuration: TimeInterval, offDuration: TimeInterval)
}

enum BLEScanDutyPolicy {
    static func plan(
        appIsActive: Bool,
        connectedCount: Int,
        hasRecentTraffic: Bool,
        highDegreeThreshold: Int = TransportConfig.bleHighDegreeThreshold,
        lowPowerMode: Bool = false
    ) -> BLEScanDutyPlan {
        if lowPowerMode && appIsActive && !hasRecentTraffic {
            if connectedCount >= highDegreeThreshold {
                return .dutyCycle(onDuration: 2.0, offDuration: 20.0)
            }
            return .dutyCycle(
                onDuration: TransportConfig.bleDutyOnDurationDense,
                offDuration: TransportConfig.bleDutyOffDurationDense
            )
        }

        // Keep scanning continuous while solo (`connectedCount == 0`) so a
        // foreground phone discovers slow backgrounded iOS peers (overflow-area
        // advertisements) immediately instead of sitting scan-off 10s of every
        // 15s. Once at least one peer is connected and traffic is quiet,
        // duty-cycle to conserve battery; background scans always stay
        // continuous because CoreBluetooth hardware-coalesces them.
        let shouldDutyCycle = appIsActive && connectedCount > 0 && !hasRecentTraffic

        guard shouldDutyCycle else {
            return .continuous
        }

        if connectedCount >= highDegreeThreshold {
            return .dutyCycle(
                onDuration: TransportConfig.bleDutyOnDurationDense,
                offDuration: TransportConfig.bleDutyOffDurationDense
            )
        }

        return .dutyCycle(
            onDuration: TransportConfig.bleDutyOnDuration,
            offDuration: TransportConfig.bleDutyOffDuration
        )
    }
}

// MARK: - Recent Peripheral Cache

/// Remembers recently seen bitchat peripherals so pending background connects
/// can be armed when the app leaves the foreground.
final class BLERecentPeripheralCache<Peripheral> {
    private struct Entry {
        let peripheral: Peripheral
        var lastSeen: Date
    }

    private var entries: [String: Entry] = [:]
    private let capacity: Int
    private let maxAge: TimeInterval

    init(
        capacity: Int = TransportConfig.bleRecentPeripheralCacheCap,
        maxAge: TimeInterval = TransportConfig.bleRecentPeripheralMaxAgeSeconds
    ) {
        self.capacity = capacity
        self.maxAge = maxAge
    }

    var count: Int { entries.count }

    func record(_ peripheral: Peripheral, peripheralID: String, at now: Date) {
        entries[peripheralID] = Entry(peripheral: peripheral, lastSeen: now)
        guard entries.count > capacity else { return }
        if let stalest = entries.min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
            entries.removeValue(forKey: stalest.key)
        }
    }

    func remove(peripheralID: String) {
        entries.removeValue(forKey: peripheralID)
    }

    func removeAll() {
        entries.removeAll()
    }

    func reconnectTargets(
        now: Date,
        limit: Int,
        excluding: (String) -> Bool
    ) -> [(peripheralID: String, peripheral: Peripheral)] {
        let cutoff = now.addingTimeInterval(-maxAge)
        entries = entries.filter { $0.value.lastSeen >= cutoff }
        guard limit > 0 else { return [] }
        return entries
            .filter { !excluding($0.key) }
            .sorted { $0.value.lastSeen > $1.value.lastSeen }
            .prefix(limit)
            .map { (peripheralID: $0.key, peripheral: $0.value.peripheral) }
    }
}

// MARK: - Fragment Scan Pause Tracker

/// Tracks overlapping fragment-train scan pauses so scanning stays paused until
/// every active train finishes or times out, and all pending timeouts cancel
/// cleanly on stop, panic reset, or Bluetooth power-off.
struct BLEFragmentScanPauseTracker<Token: Hashable, TimeoutHandle> {
    private var activePauses: [Token: TimeoutHandle] = [:]

    var isPaused: Bool {
        !activePauses.isEmpty
    }

    var activeCount: Int {
        activePauses.count
    }

    @discardableResult
    mutating func begin(
        token: Token,
        timeoutHandle: TimeoutHandle
    ) -> (becamePaused: Bool, replacedHandle: TimeoutHandle?) {
        let wasPaused = isPaused
        let replacedHandle = activePauses.updateValue(timeoutHandle, forKey: token)
        return (becamePaused: !wasPaused, replacedHandle: replacedHandle)
    }

    mutating func end(
        token: Token
    ) -> (removedHandle: TimeoutHandle?, shouldResumeScanning: Bool) {
        guard let removed = activePauses.removeValue(forKey: token) else {
            return (nil, false)
        }
        return (removed, activePauses.isEmpty)
    }

    mutating func timeoutFired(token: Token) -> Bool {
        guard activePauses.removeValue(forKey: token) != nil else {
            return false
        }
        return activePauses.isEmpty
    }

    mutating func cancelAll() -> [TimeoutHandle] {
        let handles = Array(activePauses.values)
        activePauses.removeAll(keepingCapacity: false)
        return handles
    }
}
