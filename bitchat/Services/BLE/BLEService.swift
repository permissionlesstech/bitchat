import BitLogger
import BitFoundation
import Foundation
import CoreBluetooth
import Combine
#if os(iOS)
import UIKit
#endif

/// BLEService — Bluetooth Mesh Transport
/// - Emits events exclusively via `BitchatDelegate` for UI.
/// - ChatViewModel must consume delegate callbacks (`didReceivePublicMessage`, `didReceiveNoisePayload`).
final class BLEService: NSObject {
    
    // MARK: - Constants
    
    #if DEBUG
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5A") // testnet
    #else
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C") // mainnet
    #endif
    static let characteristicUUID = CBUUID(string: "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")
    #if os(iOS)
    static let centralRestorationID = "chat.bitchat.ble.central"
    static let peripheralRestorationID = "chat.bitchat.ble.peripheral"
    #endif
    
    // Default per-fragment chunk size when link limits are unknown
    let defaultFragmentSize = TransportConfig.bleDefaultFragmentSize
    let bleMaxMTU = 512
    let maxMessageLength = TransportConfig.maxMessageLength
    let messageTTL: UInt8 = TransportConfig.messageTTLDefault
    // Flood/battery controls
    let maxInFlightAssemblies = TransportConfig.bleMaxInFlightAssemblies // cap concurrent fragment assemblies
    let highDegreeThreshold = TransportConfig.bleHighDegreeThreshold // for adaptive TTL/probabilistic relays
    
    // MARK: - Core State (5 Essential Collections)

    // 1. Consolidated BLE link tracking for both central and peripheral roles.
    var linkStateStore = BLELinkStateStore()

    // The engine-owned identity domain: per-link Noise authentication +
    // rebind containment (courier handover needs the stronger fact that a
    // session was established *on this current ingress link*, not merely
    // that some session exists for the claimed ID), and the identity↔link
    // bindings that qualify every attribution decision.
    //
    // Owned by the engine queue since the option-B flip: bleQueue hands
    // decoded packets up as (packet, linkID) and the engine attributes
    // them; bleQueue never touches these. A binding can therefore briefly
    // outlive its physical link (the delegate's retirement hop is async) —
    // every query that needs liveness joins against the physical store,
    // which the engine may sync-read via `readLinkState`.
    var _linkAuth = BLELinkAuthState()
    var _linkBindings = BLELinkBindings()
    var linkAuth: BLELinkAuthState {
        get { assertLinkIdentityEngineOwned(); return _linkAuth }
        set { assertLinkIdentityEngineOwned(); _linkAuth = newValue }
    }
    var linkBindings: BLELinkBindings {
        get { assertLinkIdentityEngineOwned(); return _linkBindings }
        set { assertLinkIdentityEngineOwned(); _linkBindings = newValue }
    }
    /// Debug-traps any identity-domain access off the engine queue — the
    /// mechanical form of the option-B ownership contract.
    func assertLinkIdentityEngineOwned() {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(messageQueue))
        #endif
    }

    // BCH-01-004: Rate-limiting for subscription-triggered announces.
    var subscriptionAnnounceLimiter = BLESubscriptionAnnounceLimiter()
    
    // 3. Peer Information (single source of truth). Lock-backed so the main
    // actor reads it directly instead of blocking on the engine queue.
    // Mutations come only from the transport's own serial queues — the
    // engine, plus the two bleQueue link-drop paths (didDisconnectPeripheral
    // / didUnsubscribeFrom) that mark a peer disconnected the moment its
    // last physical link goes; the store's lock serializes them.
    let peerRegistry = BLEPeerRegistryStore()
    
    // 4. Efficient Message Deduplication
    let messageDeduplicator = MessageDeduplicator()

    // Courier store-and-forward: envelopes this device carries for offline
    // third parties, and the trust gate for accepting deposits. The policy
    // maps (depositor key, announce-verified?) to a quota tier, or nil to
    // reject. Injectable for tests; main-actor policy because favorites live
    // on the main actor.
    var courierStore: CourierStore = .shared
    // Bulletin-board posts this device carries; injectable for tests.
    var boardStore: BoardStore = .shared
    var courierDepositPolicy: @MainActor (Data, Bool) -> CourierDepositTier? = { depositorNoiseKey, isVerifiedPeer in
        if FavoritesPersistenceService.shared.isMutualFavorite(depositorNoiseKey) { return .favorite }
        return isVerifiedPeer ? .verified : nil
    }

    // Verified one-time prekey bundles gossiped by other peers, used to seal
    // courier mail forward-secretly. Injectable for tests.
    var prekeyBundleStore: PrekeyBundleStore = .shared
    // Throttle for re-broadcasting our own (unchanged) bundle
    // (engine-confined).
    var lastPrekeyBundleSentAt: Date?
    // Prekey bundles that arrived before Noise authentication (0x21) bound
    // their owner's signing key. We retain the latest such bundle per owner
    // (bounded) and re-attempt attribution when that key arrives.
    // Engine-confined.
    var pendingPrekeyBundles: [PeerID: BitchatPacket] = [:]
    static let pendingPrekeyBundleCap = 64
    // Gateway mode: sink for received nostrCarrier packets (set by app
    // wiring, called on the main actor after transport-level checks) and the
    // runtime-toggled capability bits ORed into `PeerCapabilities.localSupported`
    // for every announce. `directedToUs` distinguishes an uplink deposit
    // addressed to this device from a downlink broadcast.
    var onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)?
    /// Fired (off-main) when a signature-verified announce is processed —
    /// the bridge courier watch refreshes its tag set on new arrivals.
    var onVerifiedPeerAnnounce: ((_ peerID: PeerID) -> Void)?

    #if DEBUG
    // Test-only tap on the outbound pipeline so multi-node tests can ferry
    // packets between in-process service instances.
    var _test_onOutboundPacket: ((BitchatPacket) -> Void)?
    /// May block a synthetic CoreBluetooth receive callback immediately
    /// before it hands a packet to `messageQueue`.
    var _test_beforeReceivePacketHandoff: (() -> Void)?
    var _test_onReceivePacketHandoff: (() -> Void)?
    var _test_onPrivateMediaSessionReconciled: ((PeerID) -> Void)?
    /// May block in tests to hold the serial message queue immediately before
    /// the deferred private-media admission check.
    var _test_beforePrivateMediaDeferredSend: ((String) -> Void)?
    /// May block the convergence-recovery callback on its global-queue thread
    /// before it enqueues onto `messageQueue`. Tests use this boundary to
    /// force the quarantine-restore handler to win the dispatch race.
    var _test_beforeHandshakeRecoveryEnqueued: ((PeerID) -> Void)?
    #endif
    var selfBroadcastTracker = BLESelfBroadcastTracker()
    let meshTopology = MeshTopologyTracker()
    // Route health for originated source routes (engine-confined).
    var sourceRouteFailures = BLESourceRouteFailureCache()

    // Mesh diagnostics (/ping): engine-confined probe and budget state.
    var meshPings = BLEMeshPingTracker()

    // 5. Fragment Reassembly (necessary for messages > MTU)
    var fragmentAssemblyBuffer = BLEFragmentAssemblyBuffer()
    var outboundFragmentTransfers = BLEOutboundFragmentTransferScheduler()
    lazy var privateMediaTransferAdmissions = BLEPrivateMediaTransferAdmissionRegistry { [weak self] transferId in
        self?.handlePrivateMediaAdmissionExpiry(transferId)
    }
    // Generation-bound private-media session state (lock-backed store: the
    // main actor answers the send policy from it synchronously, and noise
    // critical sections mutate it without re-entering the engine).
    let privateMediaSessions = BLEPrivateMediaSessionStore()
    let incomingFileStore: BLEIncomingFileStore
    
    // Simple announce throttling
    let announceThrottle = BLEAnnounceThrottle()
    
    // Application state tracking (thread-safe)
    #if os(iOS)
    let appActiveLock = NSLock()
    var _isAppActive: Bool = true  // Assume active initially
    var isAppActive: Bool {
        get { appActiveLock.withLock { _isAppActive } }
        set { appActiveLock.withLock { _isAppActive = newValue } }
    }
    #if DEBUG
    /// Last `UIApplication.shared.backgroundTimeRemaining` sampled on the
    /// main thread, cached so bleQueue status logs can read it without ever
    /// dispatching to main (see `captureBluetoothStatus` for the invariant).
    let backgroundTimeLock = NSLock()
    var _cachedBackgroundTimeRemaining: TimeInterval = .greatestFiniteMagnitude
    var cachedBackgroundTimeRemaining: TimeInterval {
        backgroundTimeLock.lock(); defer { backgroundTimeLock.unlock() }
        return _cachedBackgroundTimeRemaining
    }
    #endif
    #endif
    
    // MARK: - Core BLE Objects
    
    var centralManager: CBCentralManager?
    var peripheralManager: CBPeripheralManager?
    var characteristic: CBMutableCharacteristic?
    let shouldInitializeBluetoothManagers: Bool
    let panicLifecycleLock = NSLock()
    var _isPanicSuspended: Bool
    var panicLifecycleGeneration: UInt64 = 0
    
    // MARK: - Identity
    
    let serviceRefsLock = NSLock()
    var _noiseService: NoiseEncryptionService
    var noiseService: NoiseEncryptionService {
        get { serviceRefsLock.withLock { _noiseService } }
        set { serviceRefsLock.withLock { _noiseService = newValue } }
    }
    /// Injected so tests can compress the quarantine/rollback window;
    /// production always passes the security-constant default.
    let noiseResponderHandshakeTimeout: TimeInterval
    let identityManager: SecureIdentityStateManagerProtocol
    let keychain: KeychainManagerProtocol
    let idBridge: NostrIdentityBridge
    let localIdentityState = BLELocalIdentityStateStore()

    // MARK: - Advertising Privacy
    // No Local Name by default for maximum privacy. No rotating alias.
    
    // MARK: - Queues
    
    /// The engine queue: one serial domain that owns every piece of mesh
    /// protocol state (the former concurrent message queue and the separate
    /// collections queue it guarded state with). BLE throughput is far below
    /// what one queue serializes comfortably, and a single writer makes the
    /// old per-field ownership comments and barrier discipline structural.
    let messageQueue = DispatchQueue(label: "mesh.message")
    let messageQueueKey = DispatchSpecificKey<Void>()
    /// The only source of deferred engine work (see BLEEngineScheduling);
    /// injectable so tests drive protocol deadlines with a manual clock.
    let engineScheduler: BLEEngineScheduling
    let bleQueue = DispatchQueue(label: "mesh.bluetooth", qos: .userInitiated)
    let bleQueueKey = DispatchSpecificKey<Void>()

    var isOnBLEQueue: Bool {
        DispatchQueue.getSpecific(key: bleQueueKey) != nil
    }

    /// Runs `body` exclusively with respect to all engine-owned state.
    /// Executes inline when already on the engine queue; otherwise blocks
    /// until the engine drains the work ahead of it.
    ///
    /// Sync-edge order (deadlock freedom): main, test threads, and the
    /// gossip manager's mesh.sync queue may sync-wait on the engine; the
    /// engine sync-waits on bleQueue (`readLinkState`) and on the
    /// crypto/identity services' internal queues. None of those may ever
    /// sync-wait back on the engine — bleQueue callers hop with
    /// `messageQueue.async` instead, and debug builds trap any violation
    /// here. (The engine only ever async-dispatches into mesh.sync; its
    /// queue.sync helpers are DEBUG test entry points on test threads.)
    func onEngine<T>(_ body: () -> T) -> T {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(bleQueue))
        #endif
        if DispatchQueue.getSpecific(key: messageQueueKey) != nil {
            return body()
        }
        // queue-contract-ok: this is the single sanctioned sync entry — the
        // trap above is exactly what BLEQueueContractTests exists to protect.
        return messageQueue.sync(execute: body)
    }
    
    // Noise messages and typed payloads pending handshake completion.
    var pendingNoiseSessionQueues = BLENoiseSessionQueues()
    // Queue for notifications that failed due to full queue (bleQueue-owned,
    // like the link state store: every producer and drain runs there).
    var pendingNotifications = BLEOutboundNotificationBuffer<CBCentral>()
    // Backpressure logging fires per fragment during media transfers
    // (hundreds of lines per image); sampled via this counter, which is
    // only touched on bleQueue (no sync needed).
    var notificationBackpressureLogCount = 0

    // Accumulate long write chunks per central until a full frame decodes
    // (bleQueue-owned)
    var pendingWriteBuffers = BLEInboundWriteBuffer()
    // Relay jitter scheduling to reduce redundant floods
    var scheduledRelays = BLEScheduledRelayStore()
    // Track short-lived traffic bursts to adapt announces/scanning under load
    // (lock-backed: written by the receive pipeline, read on bleQueue)
    let recentTrafficTracker = BLERecentTrafficMonitor()

    // Ingress link tracking for duplicate and last-hop suppression
    // (engine-confined: recorded by attributeAndHandlePacket, read by
    // engine relay/routing decisions)
    var ingressLinks = BLEIngressLinkRegistry()
    // Inner message IDs of recently opened courier envelopes. Redundant
    // copies of one message ride different envelopes (each seal uses a fresh
    // ephemeral key, and bridge drops multiply across relays/couriers), so
    // envelope-level dedup can't catch them; dedup on the inner ID before
    // delivery so a duplicate costs one decrypt instead of a delivery + ack
    // + handshake each. Engine-confined.
    var openedCourierMessageIDs = BoundedIDSet(capacity: TransportConfig.courierOpenedMessageIDCap)
    let logRateLimiter = BLELogRateLimiter(defaultMinimumInterval: 5)

    // Per-peripheral write backpressure (bleQueue-owned)
    var pendingPeripheralWrites = BLEOutboundWriteBuffer()
    // Debounce duplicate disconnect notifies
    var disconnectNotifyDebouncer = BLEPeerEventDebouncer()
    // Track recently verified direct announce messageIDs → owner peerID so a
    // second unbound link carrying the identical verified announce (duplicate
    // links to one phone) can still bind safely after dedup without ever
    // binding on unverified announces. Engine-confined.
    var verifiedDirectAnnounceOwners = BoundedCache<String, PeerID>(capacity: 256, ttl: 60)
    // Store-and-forward for directed messages when we have no links
    var pendingDirectedRelays = BLEDirectedRelaySpool()
    // Debounce for 'reconnected' logs
    var reconnectLogDebouncer = BLEPeerEventDebouncer()
    // Announce-packet orchestration (queue hops stay in the environment closures)
    lazy var announceHandler = BLEAnnounceHandler(environment: makeAnnounceHandlerEnvironment())
    // Public-message orchestration (queue hops stay in the environment closures)
    lazy var publicMessageHandler = BLEPublicMessageHandler(environment: makePublicMessageHandlerEnvironment())
    // Noise handshake/encrypted orchestration (queue hops and crypto stay in the environment closures)
    lazy var noisePacketHandler = BLENoisePacketHandler(environment: makeNoisePacketHandlerEnvironment())
    // Fragment-assembly orchestration (queue hops stay in the environment closures)
    lazy var fragmentHandler = BLEFragmentHandler(environment: makeFragmentHandlerEnvironment())
    // File-transfer orchestration (queue hops stay in the environment closures)
    lazy var fileTransferHandler = BLEFileTransferHandler(environment: makeFileTransferHandlerEnvironment())

    // MARK: - Gossip Sync
    var _gossipSyncManager: GossipSyncManager?
    var gossipSyncManager: GossipSyncManager? {
        get { serviceRefsLock.withLock { _gossipSyncManager } }
        set { serviceRefsLock.withLock { _gossipSyncManager = newValue } }
    }
    let requestSyncManager = RequestSyncManager()
    
    // MARK: - Maintenance Timer
    
    var maintenanceTimer: DispatchSourceTimer?  // Single timer for all maintenance tasks
    var maintenanceCounter = 0  // Track maintenance cycles
    var maintenanceIntervalSeconds: TimeInterval = TransportConfig.bleMaintenanceInterval
    var lastMaintenanceAt = Date.distantPast  // bleQueue-confined; drives background-wake catch-up passes
    /// Whether real CoreBluetooth managers were initialized. When false (unit
    /// tests), periodic mesh background work is not started — the maintenance
    /// timer and the gossip-sync timers only drain BLE writes/notifications,
    /// re-announce, and sign/broadcast sync packets, all meaningless without
    /// Bluetooth. Leaving them running in the test process is pure background
    /// churn that aggravates flaky exit hangs.
    var meshBackgroundEnabled = false

    // MARK: - Radio (central-role policy: discovery admission, connection
    // budget, connect timeouts, background connects, scan duty, advertising)
    lazy var radio = BLERadioController(
        queue: bleQueue,
        linkStateStore: linkStateStore,
        recentTraffic: recentTrafficTracker
    )
    
    // Debounced publish to coalesce rapid changes
    let peerPublishCoalescerLock = NSLock()
    var peerPublishCoalescer = BLEPeerPublishCoalescer()
    func requestPeerDataPublish() {
        peerPublishCoalescerLock.lock()
        let action = peerPublishCoalescer.requestPublish(now: Date())
        peerPublishCoalescerLock.unlock()

        switch action {
        case .publishNow:
            publishFullPeerData()
        case .schedule(let delay):
            engineScheduler.schedule(after: delay) { [weak self] in
                guard let self = self else { return }
                self.peerPublishCoalescerLock.lock()
                self.peerPublishCoalescer.scheduledPublishFired(now: Date())
                self.peerPublishCoalescerLock.unlock()
                self.publishFullPeerData()
            }
        case .skip:
            break
        }
    }
    
    // MARK: - Initialization
    
    init(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        initializeBluetoothManagers: Bool = true,
        incomingFileStore: BLEIncomingFileStore = .shared,
        startSuspendedForPanicRecovery: Bool = false,
        noiseResponderHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryResponderHandshakeTimeout,
        engineScheduler: BLEEngineScheduling = BLEEngineDispatchScheduler()
    ) {
        self.engineScheduler = engineScheduler
        self.keychain = keychain
        self.idBridge = idBridge
        self.incomingFileStore = incomingFileStore
        self.shouldInitializeBluetoothManagers = initializeBluetoothManagers
        self._isPanicSuspended = startSuspendedForPanicRecovery
        self.noiseResponderHandshakeTimeout = noiseResponderHandshakeTimeout
        self._noiseService = NoiseEncryptionService(
            keychain: keychain,
            ordinaryResponderHandshakeTimeout: noiseResponderHandshakeTimeout
        )
        self.identityManager = identityManager
        super.init()
        
        configureNoiseServiceCallbacks(for: noiseService)
        refreshPeerIdentity()
        
        // Set queue key for identification
        messageQueue.setSpecific(key: messageQueueKey, value: ())
        engineScheduler.activate(engineQueue: messageQueue)
        radio.delegate = self
        radio.peripheralDelegate = self
        
        // Set up application state tracking (iOS only)
        #if os(iOS)
        // Check initial state on main thread. The background-budget cache is
        // seeded here too: a background-restore launch captures Bluetooth
        // status before any lifecycle notification fires, and the init-time
        // sentinel would log a meaningless bgRemaining=∞ for exactly the
        // wake window that matters.
        if Thread.isMainThread {
            isAppActive = UIApplication.shared.applicationState == .active
            #if DEBUG
            refreshCachedBackgroundTimeRemaining()
            #endif
        } else {
            // queue-contract-ok: init-time only — no engine or bleQueue work
            // exists yet that main could be sync-waiting on, so this cannot
            // pair into a cycle. Everything after init caches main-actor
            // state instead (see scheduleBluetoothStatusSample).
            DispatchQueue.main.sync {
                isAppActive = UIApplication.shared.applicationState == .active
                #if DEBUG
                refreshCachedBackgroundTimeRemaining()
                #endif
            }
        }
        
        // Observe application state changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        #endif
        
        // Tag BLE queue for re-entrancy detection
        bleQueue.setSpecific(key: bleQueueKey, value: ())
        // Link state is owned exclusively by bleQueue; debug builds trap
        // any access from another queue (cross-queue reads use readLinkState).
        linkStateStore.assumeOwnership(of: bleQueue)

        // Immediately refresh BLE scan options and idle cadence when Low Power Mode toggles.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(powerStateDidChange),
            name: .NSProcessInfoPowerStateDidChange,
            object: nil
        )

        if !startSuspendedForPanicRecovery {
            initializeBluetoothManagersIfNeeded()
        }
        
        // Single maintenance timer for all periodic tasks (dispatch-based for
        // determinism). Only run it when real Bluetooth managers exist.
        meshBackgroundEnabled = initializeBluetoothManagers
        if !startSuspendedForPanicRecovery {
            startMaintenanceTimer()
        }

        // Publish initial empty state
        requestPeerDataPublish()

        // Initialize gossip sync manager
        if !startSuspendedForPanicRecovery {
            restartGossipManager()
        }
    }

    var isPanicSuspended: Bool {
        panicLifecycleLock.lock()
        defer { panicLifecycleLock.unlock() }
        return _isPanicSuspended
    }

    func setPanicSuspended(_ suspended: Bool) {
        panicLifecycleLock.lock()
        if suspended {
            panicLifecycleGeneration &+= 1
        }
        _isPanicSuspended = suspended
        panicLifecycleLock.unlock()
    }

    func capturePanicLifecycleGeneration() -> UInt64? {
        panicLifecycleLock.lock()
        defer { panicLifecycleLock.unlock() }
        return _isPanicSuspended ? nil : panicLifecycleGeneration
    }

    func isCurrentPanicLifecycleGeneration(_ generation: UInt64) -> Bool {
        panicLifecycleLock.lock()
        defer { panicLifecycleLock.unlock() }
        return !_isPanicSuspended && panicLifecycleGeneration == generation
    }

    func initializeBluetoothManagersIfNeeded() {
        guard shouldInitializeBluetoothManagers,
              centralManager == nil,
              peripheralManager == nil,
              !isPanicSuspended else { return }

        // Initialize BLE on its dedicated delegate queue. On iOS, retain the
        // restoration identifiers even when construction was deferred by a
        // pending panic-recovery latch.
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
    
    func restartGossipManager() {
        guard !isPanicSuspended else { return }
        // Stop existing
        gossipSyncManager?.stop()
        
        let config = GossipSyncManager.Config()

        // Only real Bluetooth sessions archive to disk; unit tests stay hermetic.
        let archive = meshBackgroundEnabled ? GossipMessageArchive() : nil
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager, archive: archive)
        manager.delegate = self
        // Board posts sync from the board store (their retention owner) so
        // deleted/expired posts drop out of rounds immediately. Real sessions
        // only, matching the archive: unit tests stay hermetic.
        if meshBackgroundEnabled {
            manager.boardPacketsProvider = { [weak self] in
                self?.boardStore.syncCandidates() ?? []
            }
        }
        // Only start the periodic sync timers when real Bluetooth exists. In unit
        // tests there is no mesh to sync with, and the periodic sign/broadcast
        // churn just keeps the process busy and aggravates flaky exit hangs.
        if meshBackgroundEnabled {
            manager.start()
        }
        gossipSyncManager = manager
    }

    // No advertising policy to set; we never include Local Name in adverts.
    
    deinit {
        maintenanceTimer?.cancel()
        radio.stopDutyCycle()
        centralManager?.stopScan()
        peripheralManager?.stopAdvertising()
        #if os(iOS)
        NotificationCenter.default.removeObserver(self)
        #endif
    }

    /// Close radio admission before application state starts disappearing.
    /// CoreBluetooth callbacks consult the same gate and cannot restart scan
    /// or advertising while the full panic transaction is incomplete.
    func suspendForPanicReset() {
        setPanicSuspended(true)
        noisePacketHandler.resetForPanic()
        gossipSyncManager?.stop()
        gossipSyncManager = nil
        // Stop the radio and drain CoreBluetooth's delegate queue first. A
        // callback may already have passed its initial suspension check; the
        // bleQueue drain forces its final messageQueue handoff to happen
        // before the receive barrier below.
        stopServicesImmediatelyForPanic()
        // Drain every receive/send submitted by callbacks that finished ahead
        // of the radio stop. Later callbacks observe the closed lifecycle, and
        // generation-bound handoffs that raced this barrier reject themselves.
        // Clear the old identity's bounded early-ciphertext queue again after
        // those callbacks drain so none can repopulate it after the first wipe.
        onEngine {
            noisePacketHandler.resetForPanic()
        }
        clearEmergencySessionState()
    }

    /// Reopen the radio only after media deletion and recovery-marker commit.
    func completePanicReset(restartServices: Bool) {
        // The media wipe ran on this same shared store and reset its receipt
        // cache, but a callback drained during suspension may have re-read
        // the pre-wipe ledger. Drop the cache again before admission reopens
        // so the next lookup rebuilds from the wiped directory.
        incomingFileStore.resetPrivateMediaReceiptsForPanic()
        setPanicSuspended(false)
        guard restartServices else { return }
        startServices()
        sendAnnounce(forceSend: true)
    }

    /// Atomically reloads `NoiseEncryptionService` from Keychain after an
    /// identity restore or Mac ↔ iPhone device link (preserving the newly
    /// imported Curve25519 static key and Ed25519 signing key).
    func reloadIdentityFromKeychain() {
        onEngine {
            noisePacketHandler.resetForPanic()
            pendingNoiseSessionQueues.removeAll()
            noiseService.clearEphemeralStateForPanic()
            let reloaded = NoiseEncryptionService(
                keychain: keychain,
                ordinaryResponderHandshakeTimeout: noiseResponderHandshakeTimeout
            )
            noiseService = reloaded
            configureNoiseServiceCallbacks(for: reloaded)
            refreshPeerIdentity()
            selfBroadcastTracker.removeAll()
            announceThrottle.reset()
        }
        requestPeerDataPublish()
    }

    func resetIdentityForPanic(
        currentNickname: String,
        restartServices: Bool = true
    ) {
        gossipSyncManager?.stop()
        gossipSyncManager = nil
        // Discard deferred pre-panic ciphertext and all engine-owned transfer/
        // routing state in one atomic engine slot behind any in-flight receives.
        let panicReset = onEngine {
            noisePacketHandler.resetForPanic()
            pendingNoiseSessionQueues.removeAll()
            let transfers = outboundFragmentTransfers.removeAll()
            fragmentAssemblyBuffer.removeAll()
            pendingDirectedRelays.removeAll()
            ingressLinks.removeAll()
            verifiedDirectAnnounceOwners.removeAll()
            // Bundles deferred before the wipe name pre-panic peers. A later
            // Noise authentication must not ingest them into the fresh store.
            pendingPrekeyBundles.removeAll()
            recentTrafficTracker.removeAll()
            scheduledRelays.cancelAll()
            // Proofs and revalidation epochs die with the identity; the
            // rebind/retirement cooldowns deliberately survive (see
            // BLELinkAuthState.removeAll).
            linkAuth.removeAll()
            // The new identity owes no announce-throttle debt: without this,
            // a panic within the forced minimum interval of the last
            // announce swallows the rotation announce and the new identity
            // stays invisible until the next maintenance cycle.
            announceThrottle.reset()
            // These callbacks belong to pre-panic transfer state. Invoking
            // them would let queued UI work recreate or resend wiped media.
            privateMediaSessions.panicReset()
            // Let the post-panic identity publish its fresh bundle promptly.
            lastPrekeyBundleSentAt = nil
            reconnectLogDebouncer.removeAll()
            return transfers
        }

        for entry in panicReset {
            entry.workItems.forEach { $0.cancel() }
            TransferProgressManager.shared.cancel(id: entry.id)
        }

        bleQueue.sync {
            pendingPeripheralWrites.removeAll()
            pendingNotifications.removeAll()
            pendingWriteBuffers.removeAll()
            radio.reset()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                disconnectNotifyDebouncer.removeAll()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.disconnectNotifyDebouncer.removeAll()
            }
        }

        // The crypto-service replacement and the derived identity swap must be
        // one atomic unit with respect to messageQueue senders: a queued send
        // must never observe the new Noise service alongside the old peer ID
        // (it would sign with the new identity while carrying the old sender).
        // refreshPeerIdentity() executes inline here via its re-entrancy check.
        onEngine {
            noiseService.clearEphemeralStateForPanic()
            noiseService.clearPersistentIdentity()

            let newNoise = NoiseEncryptionService(
                keychain: keychain,
                ordinaryResponderHandshakeTimeout: noiseResponderHandshakeTimeout
            )
            noiseService = newNoise
            configureNoiseServiceCallbacks(for: newNoise)
            refreshPeerIdentity()
            selfBroadcastTracker.removeAll()
        }
        // Keep the transport silent until the application-level transaction
        // has also removed its media and committed both recovery markers.
        // Set through the identity store directly (not setNickname(_:), which
        // would force-send an announce and break that silence).
        localIdentityState.setNickname(currentNickname)
        messageDeduplicator.reset()
        requestPeerDataPublish()
        if restartServices {
            restartGossipManager()
            startServices()
            sendAnnounce(forceSend: true)
        }
    }
    
    // Ensure this runs on message queue to avoid main thread blocking
    func sendMessage(_ content: String, mentions: [String] = [], to recipientID: PeerID? = nil, messageID: String? = nil, timestamp: Date? = nil) {
        // Call directly if already on messageQueue, otherwise dispatch
        if DispatchQueue.getSpecific(key: messageQueueKey) == nil {
            messageQueue.async { [weak self] in
                self?.sendMessage(content, mentions: mentions, to: recipientID, messageID: messageID, timestamp: timestamp)
            }
            return
        }
        guard !isPanicSuspended else { return }
        
        guard content.count <= maxMessageLength else {
            SecureLogger.error("Message too long: \(content.count) chars", category: .ble)
            return
        }
        
        if let recipientID {
            sendPrivateMessage(content, to: recipientID, messageID: messageID ?? UUID().uuidString)
            return
        }
        
        // Public broadcast
        let sendDate = timestamp ?? Date()
        guard let signedPacket = buildSignedBroadcastPacket(
            type: .message,
            payload: Data(content.utf8),
            timestamp: sendDate,
            logLabel: "public message"
        ) else { return }
        markSelfBroadcastProcessed(signedPacket)
        if let messageID {
            selfBroadcastTracker.record(messageID: messageID, packet: signedPacket, sentAt: sendDate)
        }
        // Call synchronously since we're already on background queue
        broadcastPacket(signedPacket)
        // Track our own broadcast for sync
        gossipSyncManager?.onPublicPacketSeen(signedPacket)
    }

    func buildSignedBroadcastPacket(
        type: MessageType,
        payload: Data,
        timestamp: Date = Date(),
        version: UInt8 = 1,
        logLabel: String
    ) -> BitchatPacket? {
        let basePacket = BitchatPacket(
            type: type.rawValue,
            senderID: myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(timestamp.timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: messageTTL,
            version: version
        )
        guard let signedPacket = noiseService.signPacket(basePacket) else {
            SecureLogger.error("❌ Failed to sign \(logLabel)", category: .security)
            return nil
        }
        return signedPacket
    }

    func markSelfBroadcastProcessed(_ packet: BitchatPacket) {
        messageDeduplicator.markProcessed(BLEIngressLinkRegistry.messageID(for: packet))
    }
    
    // MARK: - Transport Protocol Conformance

    // MARK: Delegates

    weak var eventDelegate: TransportEventDelegate?
    weak var peerEventsDelegate: TransportPeerEventsDelegate?

    func currentPeerSnapshots() -> [TransportPeerSnapshot] {
        peerRegistry.transportSnapshots(selfNickname: myNickname)
    }
    
    // MARK: Identity

    /// Derived from the Noise identity fingerprint. Reads can originate from
    /// the main actor, message queue, Bluetooth queue, and maintenance timer,
    /// so all three local identity fields live in one lock-backed snapshot.
    var myPeerID: PeerID { localIdentityState.snapshot().peerID }
    var myNickname: String { localIdentityState.snapshot().nickname }
    var myPeerIDData: Data { localIdentityState.snapshot().peerIDData }

    /// Sole mutator for `myNickname`: updates the stored value and force-sends
    /// an announce so peers learn the new name.
    func setNickname(_ nickname: String) {
        localIdentityState.setNickname(nickname)
        // Send announce to notify peers of nickname change (force send)
        sendAnnounce(forceSend: true)
    }
    
    // MARK: Lifecycle
    
    /// Creates and starts the periodic maintenance timer if it is not already
    /// running. Serialized onto `bleQueue` so `maintenanceTimer` and
    /// `maintenanceIntervalSeconds` stay strictly bleQueue-confined across
    /// start, cadence updates, and shutdown.
    func startMaintenanceTimer() {
        let start = { [weak self] in
            guard let self,
                  !self.isPanicSuspended,
                  self.meshBackgroundEnabled,
                  self.maintenanceTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.bleQueue)
            self.maintenanceIntervalSeconds = TransportConfig.bleMaintenanceInterval
            timer.schedule(deadline: .now() + TransportConfig.bleMaintenanceInterval,
                           repeating: TransportConfig.bleMaintenanceInterval,
                           leeway: .seconds(TransportConfig.bleMaintenanceLeewaySeconds))
            timer.setEventHandler { [weak self] in
                self?.performMaintenance()
            }
            timer.resume()
            self.maintenanceTimer = timer
        }
        if isOnBLEQueue {
            start()
        } else {
            bleQueue.sync(execute: start)
        }
    }

    /// Stretches the maintenance timer when completely idle (no active links,
    /// no known peers, no queued candidates, no pending buffers) and snaps
    /// back to the standard active cadence as soon as peers, candidates, or
    /// traffic return so fragment stall recovery and retries stay unchanged.
    /// Must run on `bleQueue`.
    func updateMaintenanceCadence(isIdle: Bool) {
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

    /// Shared idle predicate (bleQueue-confined): true only when no physical links,
    /// known peers, queued candidates, or pending outbound buffers remain.
    func isCompletelyIdle(hasActiveLinks: Bool, hasNoPeers: Bool) -> Bool {
        !hasActiveLinks
            && hasNoPeers
            && radio.candidateCount == 0
            && pendingNotifications.isEmpty
            && pendingPeripheralWrites.isEmpty
    }

    /// Snaps maintenance cadence back to active when a link comes online on `bleQueue`.
    func wakeMaintenanceCadenceIfNeeded() {
        updateMaintenanceCadence(isIdle: false)
    }

    @objc private func powerStateDidChange() {
        bleQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            let (connectedCount, hasNoPeers) = self.peerRegistry.read { ($0.connectedCount, $0.isEmpty) }
            self.radio.updateScanningDutyCycle(connectedCount: connectedCount)
            let isIdle = self.isCompletelyIdle(
                hasActiveLinks: self.linkStateStore.hasActiveLinks,
                hasNoPeers: hasNoPeers
            )
            self.updateMaintenanceCadence(isIdle: isIdle)
        }
    }

    func startServices() {
        guard let lifecycleGeneration =
                capturePanicLifecycleGeneration() else { return }
        logStartupIdentityBanner()
        initializeBluetoothManagersIfNeeded()
        if gossipSyncManager == nil {
            restartGossipManager()
        }
        // Restart the maintenance timer if a prior stopServices() cancelled it
        // (e.g. the panic flow), otherwise periodic announces, peer reconciliation
        // and cache cleanup would never resume until app restart.
        startMaintenanceTimer()

        // Start BLE services on bleQueue to preserve CoreBluetooth queue affinity
        // and route scanning through radio so scan options and pauses stay consistent.
        bleQueue.async { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(lifecycleGeneration) else { return }
            self.radio.startScanning()
            // Restart peripheral advertising if Bluetooth is already powered on
            // (e.g. after stopServicesImmediatelyForPanic() stopped advertising
            // without tearing down the CBPeripheralManager).
            if let pm = self.peripheralManager, pm.state == .poweredOn, !pm.isAdvertising {
                pm.startAdvertising(BLERadioController.advertisementData())
            }
        }
        
        // Send initial announce after services are ready
        // Use longer delay to avoid conflicts with other announces
        engineScheduler.schedule(after: TransportConfig.bleInitialAnnounceDelaySeconds) { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(
                    lifecycleGeneration
                  ) else { return }
            self.sendAnnounce(forceSend: true)
        }
    }
    
    func stopServices() {
        let localIdentity = localIdentityState.snapshot()
        // Send leave message synchronously to ensure delivery
        var leavePacket = BitchatPacket(
            type: MessageType.leave.rawValue,
            senderID: localIdentity.peerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data(),
            signature: nil,
            ttl: messageTTL
        )

        if let signed = noiseService.signPacket(leavePacket) {
            leavePacket = signed
        }

        // Send immediately to all connected peers (synchronized access to BLE state)
        if let data = leavePacket.toBinaryData(padding: false) {
            let leavePriority = BLEOutboundPacketPolicy.priority(for: leavePacket, data: data)

            // Snapshot BLE state under bleQueue to avoid races with delegate callbacks
            let (peripheralStates, centralsCount, char) = bleQueue.sync {
                (linkStateStore.peripheralStates, linkStateStore.subscribedCentralCount, characteristic)
            }

            // Send to peripherals we're connected to as central
            for state in peripheralStates where state.isConnected {
                if let characteristic = state.characteristic {
                    writeOrEnqueue(data, to: state.peripheral, characteristic: characteristic, priority: leavePriority)
                }
            }

            // Send to centrals subscribed to us as peripheral (on bleQueue to
            // stay affine with CBPeripheralManager delegate callbacks).
            if centralsCount > 0, let ch = char {
                bleQueue.sync {
                    _ = self.peripheralManager?.updateValue(data, for: ch, onSubscribedCentrals: nil)
                }
            }
        }

        // Give leave message a moment to send (cooperative delay allows BLE callbacks to fire)
        let deadline = Date().addingTimeInterval(TransportConfig.bleThreadSleepWriteShortDelaySeconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        shutdownRadioAndDisconnectPeripherals()
    }

    /// Panic cannot spend its security boundary sending a signed LEAVE or
    /// pumping the main run loop. Close the radio and timers immediately;
    /// the identity/session cleanup follows synchronously.
    func stopServicesImmediatelyForPanic() {
        shutdownRadioAndDisconnectPeripherals()
    }

    func shutdownRadioAndDisconnectPeripherals() {
        // Clear pending notifications, stop timers/duty-cycle, and tear down
        // CoreBluetooth radio activity on bleQueue so shutdown cannot race
        // delegate callbacks or in-flight scan-resume work.
        bleQueue.sync {
            pendingNotifications.removeAll()
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            radio.stopDutyCycle()
            radio.cancelFragmentScanPauses()
            centralManager?.stopScan()
            peripheralManager?.stopAdvertising()
            for state in linkStateStore.peripheralStates {
                centralManager?.cancelPeripheralConnection(state.peripheral)
            }
        }
    }
    
    func emergencyDisconnectAll() {
        stopServices()
        clearEmergencySessionState()
    }

    func clearEmergencySessionState() {
        // Clear all sessions and peers
        let cancelled = onEngine {
            let entries = outboundFragmentTransfers.removeAll().map {
                (id: $0.id, items: $0.workItems)
            }
            let pingTimeouts = meshPings.reset()
            peerRegistry.mutate { $0.removeAll() }
            fragmentAssemblyBuffer.removeAll()
            sourceRouteFailures = BLESourceRouteFailureCache()
            // Also clear pending message queues to avoid stale state across sessions
            pendingNoiseSessionQueues.removeAll()
            pendingDirectedRelays.removeAll()
            // Identity domain is engine-owned: bindings and link proofs
            // clear here, physical link state clears on bleQueue below.
            linkBindings.removeAll()
            linkAuth.removeAll()
            return (transfers: entries, pingTimeouts: pingTimeouts)
        }

        for entry in cancelled.transfers {
            entry.items.forEach { $0.cancel() }
            TransferProgressManager.shared.cancel(id: entry.id)
        }
        cancelled.pingTimeouts.forEach { $0.cancel() }

        // Clear processed messages
        messageDeduplicator.reset()

        // Clear peripheral references (synchronized access to avoid races with BLE callbacks)
        bleQueue.sync {
            linkStateStore.clearAll()
            radio.reset()
            subscriptionAnnounceLimiter.removeAll()
        }
        meshTopology.reset()
    }
    
    // MARK: Connectivity and peers
    
    func isPeerConnected(_ peerID: PeerID) -> Bool {
        // Accept both 16-hex short IDs and 64-hex Noise keys
        return peerRegistry.isConnected(peerID)
    }

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        // Accept both 16-hex short IDs and 64-hex Noise keys
        peerRegistry.isReachable(peerID, now: Date())
    }

    func canDeliverSecurely(to peerID: PeerID) -> Bool {
        // A live link binding alone is forgeable: the rotation heal rebinds a
        // link on a signature-verified "direct" announce, but directness rides
        // on the unsigned TTL, so a replayed announce can bind an absent
        // peer's ID to the replayer's link. An established Noise session
        // proves the other end of the link holds the peer's private key.
        //
        // Sessions are keyed by the short wire ID, so normalize like
        // isPeerConnected does — a send keyed by the full 64-hex Noise key
        // must not misread an established session as insecure.
        noiseService.hasEstablishedSession(with: peerID.toShort())
    }

    func peerNickname(peerID: PeerID) -> String? {
        peerRegistry.nickname(for: peerID, connectedOnly: true)
    }

    /// Capabilities the peer advertised in its last verified announce.
    /// Empty for peers that predate the capabilities TLV.
    func peerCapabilities(_ peerID: PeerID) -> PeerCapabilities {
        peerRegistry.capabilities(for: peerID)
    }

    func authenticatedPrivateMediaReceiptSessionGeneration(
        to peerID: PeerID
    ) -> UUID? {
        let normalizedPeerID = peerID.toShort()
        let currentNoiseGeneration =
            noiseService.sessionGeneration(for: normalizedPeerID)
        return privateMediaSessions.receiptSessionGeneration(
            for: normalizedPeerID,
            currentNoiseGeneration: currentNoiseGeneration
        )
    }

    func privateMediaPolicyFingerprint(
        for peerID: PeerID,
        expectedSessionGeneration: UUID?
    ) -> String? {
        let normalizedPeerID = peerID.toShort()
        if let expectedSessionGeneration,
           noiseService.sessionGeneration(for: normalizedPeerID)
                == expectedSessionGeneration,
           let fingerprint = noiseService.getPeerFingerprint(normalizedPeerID),
           noiseService.sessionGeneration(for: normalizedPeerID)
                == expectedSessionGeneration {
            // The exact authenticated Noise static key is stronger than a
            // registry entry populated by a public announce.
            return fingerprint
        }
        return peerRegistry.info(for: normalizedPeerID)?
            .noisePublicKey?
            .sha256Fingerprint()
    }

    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy {
        let normalizedPeerID = peerID.toShort()
        let state: (
            capabilities: PeerCapabilities,
            fingerprint: String?,
            sessionGeneration: UUID?,
            authenticatedState: BLEAuthenticatedPeerStateObservation?,
            timedOut: BLEPrivateMediaProofTimeoutMarker?
        ) = {
            let info = peerRegistry.info(for: normalizedPeerID)
            let session = privateMediaSessions.policyInputs(for: normalizedPeerID)
            return (
                info?.capabilities ?? [],
                info?.noisePublicKey?.sha256Fingerprint(),
                session.sessionGeneration,
                session.authenticatedState,
                session.timedOut
            )
        }()
        let currentNoiseGeneration = noiseService.sessionGeneration(for: normalizedPeerID)

        // A session replacement can happen before its authentication callback
        // reaches messageQueue. Never reuse an observation from the previous
        // transport generation during that window.
        if state.sessionGeneration != currentNoiseGeneration {
            return .awaitingCapabilityProof
        }

        guard let fingerprint = privateMediaPolicyFingerprint(
            for: normalizedPeerID,
            expectedSessionGeneration: state.sessionGeneration
        ) ?? state.fingerprint else {
            // A raw fallback must be bound to the stable Noise key from a
            // verified registry entry; a routing ID alone can rotate or be
            // spoofed. Without that key neither proof nor safe migration state
            // can be attributed.
            return .blockedDowngrade
        }

        let wasPreviouslyCapable = identityManager.hasObservedPrivateMediaCapability(
            fingerprint: fingerprint
        )

        if let authenticated = state.authenticatedState,
           authenticated.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
           authenticated.sessionGeneration == state.sessionGeneration {
            if authenticated.capabilities.contains(.privateMedia) {
                return .encrypted
            }
            return wasPreviouslyCapable ? .blockedDowngrade : .legacyRequiresConsent
        }

        if let timedOut = state.timedOut,
           timedOut.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
           timedOut.sessionGeneration == state.sessionGeneration {
            return wasPreviouslyCapable ? .blockedDowngrade : .legacyRequiresConsent
        }

        // The announce bit is a discovery hint only. It can trigger a Noise
        // handshake, but it cannot select encrypted media or create a durable
        // pin because anyone can copy a public Noise key into a self-signed
        // announce. A prior pin also re-confirms on each replacement session
        // so an authenticated no-bit response becomes a visible downgrade.
        if state.capabilities.contains(.privateMedia) || wasPreviouslyCapable {
            return .awaitingCapabilityProof
        }

        // Old clients that never advertised the bit remain eligible only for
        // the explicit, invocation-scoped legacy consent path.
        return .legacyRequiresConsent
    }

    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor (PrivateMediaSendPolicy) -> Void
    ) {
        let normalizedPeerID = peerID.toShort()
        messageQueue.async { [weak self] in
            guard let self else { return }
            let immediate = self.privateMediaSendPolicy(to: normalizedPeerID)
            guard immediate == .awaitingCapabilityProof else {
                self.completePrivateMediaPolicyResolution([completion], with: immediate)
                return
            }

            let generation = self.privateMediaSessions.currentGeneration(for: normalizedPeerID)
            let fingerprint = self.privateMediaPolicyFingerprint(
                for: normalizedPeerID,
                expectedSessionGeneration: generation
            )
            guard let fingerprint else {
                self.completePrivateMediaPolicyResolution([completion], with: .blockedDowngrade)
                return
            }

            let requestID = UUID()
            let registration = self.privateMediaSessions.registerPolicyResolution(
                for: normalizedPeerID,
                fingerprint: fingerprint,
                requestID: requestID,
                completion: completion
            )

            guard registration.registered else {
                self.completePrivateMediaPolicyResolution([completion], with: .blockedDowngrade)
                return
            }
            if registration.shouldSchedule {
                self.schedulePrivateMediaProofTimeout(
                    for: normalizedPeerID,
                    fingerprint: fingerprint,
                    sessionGeneration: registration.generation,
                    nonce: registration.nonce
                )
            }

            if !self.noiseService.hasEstablishedSession(with: normalizedPeerID) {
                self.initiateNoiseHandshake(with: normalizedPeerID)
            }
        }
    }

    func completePrivateMediaPolicyResolution(
        _ completions: [@MainActor (PrivateMediaSendPolicy) -> Void],
        with policy: PrivateMediaSendPolicy
    ) {
        guard !completions.isEmpty else { return }
        notifyUI {
            completions.forEach { $0(policy) }
        }
    }

    func schedulePrivateMediaProofTimeout(
        for peerID: PeerID,
        fingerprint: String,
        sessionGeneration: UUID?,
        nonce: UUID
    ) {
        engineScheduler.schedule(after: TransportConfig.privateMediaCapabilityProofTimeoutSeconds) { [weak self] in
            self?.handlePrivateMediaProofTimeout(
                for: peerID,
                fingerprint: fingerprint,
                sessionGeneration: sessionGeneration,
                nonce: nonce
            )
        }
    }

    func handlePrivateMediaProofTimeout(
        for peerID: PeerID,
        fingerprint: String,
        sessionGeneration: UUID?,
        nonce: UUID
    ) {
        let expiration = privateMediaSessions.expireProofDeadline(
            for: peerID,
            fingerprint: fingerprint,
            sessionGeneration: sessionGeneration,
            nonce: nonce
        )
        guard expiration.expired else { return }
        let policy = privateMediaSendPolicy(to: peerID)
        // The drain encrypts under the current session and never re-queues.
        // With the handshake still in flight past this deadline, every
        // encryption would fail and each parked ack, receipt or payload would
        // be dropped; leave them for the handshake-completion drain instead.
        if !expiration.deferredOutbound,
           noiseService.hasEstablishedSession(with: peerID) {
            sendPendingNoisePayloadsAfterHandshake(for: peerID)
        }
        completePrivateMediaPolicyResolution(expiration.completions, with: policy)
    }

    /// Enables or disables a runtime-advertised capability bit (e.g. the
    /// internet-gateway toggle) and re-announces so peers learn promptly.
    /// Build-time bits stay in `PeerCapabilities.localSupported`.
    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {
        guard localIdentityState.setCapability(capability, enabled: enabled) else { return }
        sendAnnounce(forceSend: true)
    }

    /// Reachable peers currently advertising the `.gateway` capability.
    func reachableGatewayPeers() -> [PeerID] {
        peerRegistry.reachablePeers(advertising: .gateway, now: Date())
    }

    /// Reachable peers currently advertising the `.bridge` capability.
    func reachableBridgePeers() -> [PeerID] {
        peerRegistry.reachablePeers(advertising: .bridge, now: Date())
    }

    /// A rendezvous cell advertised by a reachable bridge-capable peer's announce.
    func advertisedBridgeGeohash() -> String? {
        peerRegistry.advertisedBridgeGeohash(now: Date())
    }

    /// The rendezvous cell this device advertises in its own announces while
    /// bridging with the gateway toggle on. Set from the main actor; the
    /// value rides the next (forced) announce.
    func setLocalBridgeGeohash(_ cell: String?) {
        guard localIdentityState.setBridgeGeohash(cell) else { return }
        sendAnnounce(forceSend: true)
    }

    func getPeerNicknames() -> [PeerID: String] {
        peerRegistry.displayNicknames(selfNickname: myNickname)
    }
    
    // MARK: Protocol utilities
    
    func getFingerprint(for peerID: PeerID) -> String? {
        peerRegistry.fingerprint(for: peerID)
    }
    
    func getNoiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        if noiseService.hasEstablishedSession(with: peerID) {
            return .established
        } else if noiseService.hasSession(with: peerID) {
            return .handshaking
        } else {
            return .none
        }
    }
    
    func triggerHandshake(with peerID: PeerID) {
        // Callers are on the main actor; the handshake broadcast sync-waits
        // on bleQueue for link state, so hop off main first.
        messageQueue.async { [weak self] in
            self?.initiateNoiseHandshake(with: peerID)
        }
    }
    
    // MARK: Noise identity/session access (narrow Transport wrappers)

    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? {
        noiseService.getPeerPublicKeyData(peerID)
    }

    func noiseIdentityFingerprint() -> String {
        noiseService.getIdentityFingerprint()
    }

    func noiseStaticPublicKeyData() -> Data {
        noiseService.getStaticPublicKeyData()
    }

    func noiseSigningPublicKeyData() -> Data {
        noiseService.getSigningPublicKeyData()
    }

    func noiseSignData(_ data: Data) -> Data? {
        noiseService.signData(data)
    }

    func noiseVerifySignature(_ signature: Data, for data: Data, publicKey: Data) -> Bool {
        noiseService.verifySignature(signature, for: data, publicKey: publicKey)
    }

    let externalNoiseCallbacksLock = NSLock()
    var externalPeerAuthenticatedHandlers: [(PeerID, String) -> Void] = []
    var externalHandshakeRequiredHandler: ((PeerID) -> Void)?

    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {
        // Persist externally installed callbacks so `resetIdentityForPanic()`
        // re-attaches them when it creates a fresh `NoiseEncryptionService`.
        externalNoiseCallbacksLock.lock()
        externalPeerAuthenticatedHandlers.append(onPeerAuthenticated)
        externalHandshakeRequiredHandler = onHandshakeRequired
        externalNoiseCallbacksLock.unlock()

        // `onPeerAuthenticated` is additive (the encryption service keeps an
        // array of handlers); `onHandshakeRequired` is a single slot.
        noiseService.onPeerAuthenticated = onPeerAuthenticated
        noiseService.onHandshakeRequired = onHandshakeRequired
    }

    func getCurrentBluetoothState() -> CBManagerState {
        return centralManager?.state ?? .unknown
    }

}
