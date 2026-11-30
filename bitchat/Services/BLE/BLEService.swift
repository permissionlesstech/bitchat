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
    private static let centralRestorationID = "chat.bitchat.ble.central"
    private static let peripheralRestorationID = "chat.bitchat.ble.peripheral"
    
    // Default per-fragment chunk size when link limits are unknown
    let defaultFragmentSize = TransportConfig.bleDefaultFragmentSize
    let bleMaxMTU = 512
    private let maxMessageLength = TransportConfig.maxMessageLength
    let messageTTL: UInt8 = TransportConfig.messageTTLDefault
    // Flood/battery controls
    let maxInFlightAssemblies = TransportConfig.bleMaxInFlightAssemblies // cap concurrent fragment assemblies
    private let highDegreeThreshold = TransportConfig.bleHighDegreeThreshold // for adaptive TTL/probabilistic relays
    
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
    private var _linkAuth = BLELinkAuthState()
    private var _linkBindings = BLELinkBindings()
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
    private func assertLinkIdentityEngineOwned() {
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
    // Prekey bundles that arrived before their owner's verified announce bound
    // a signing key. Over the air a bundle can still arrive before the
    // announce it depends on; we retain the latest such bundle per owner
    // (bounded) and re-attempt attribution when the announce lands.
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
    private let appActiveLock = NSLock()
    private var _isAppActive: Bool = true  // Assume active initially
    var isAppActive: Bool {
        get { appActiveLock.withLock { _isAppActive } }
        set { appActiveLock.withLock { _isAppActive = newValue } }
    }
    #if DEBUG
    /// Last `UIApplication.shared.backgroundTimeRemaining` sampled on the
    /// main thread, cached so bleQueue status logs can read it without ever
    /// dispatching to main (see `captureBluetoothStatus` for the invariant).
    private let backgroundTimeLock = NSLock()
    private var _cachedBackgroundTimeRemaining: TimeInterval = .greatestFiniteMagnitude
    private var cachedBackgroundTimeRemaining: TimeInterval {
        backgroundTimeLock.lock(); defer { backgroundTimeLock.unlock() }
        return _cachedBackgroundTimeRemaining
    }
    #endif
    #endif
    
    // MARK: - Core BLE Objects
    
    var centralManager: CBCentralManager?
    var peripheralManager: CBPeripheralManager?
    var characteristic: CBMutableCharacteristic?
    private let shouldInitializeBluetoothManagers: Bool
    private let panicLifecycleLock = NSLock()
    private var _isPanicSuspended: Bool
    private var panicLifecycleGeneration: UInt64 = 0
    
    // MARK: - Identity
    
    private let serviceRefsLock = NSLock()
    private var _noiseService: NoiseEncryptionService
    var noiseService: NoiseEncryptionService {
        get { serviceRefsLock.withLock { _noiseService } }
        set { serviceRefsLock.withLock { _noiseService = newValue } }
    }
    /// Injected so tests can compress the quarantine/rollback window;
    /// production always passes the security-constant default.
    private let noiseResponderHandshakeTimeout: TimeInterval
    let identityManager: SecureIdentityStateManagerProtocol
    private let keychain: KeychainManagerProtocol
    private let idBridge: NostrIdentityBridge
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
    private let bleQueueKey = DispatchSpecificKey<Void>()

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
    // (lock-backed: recorded on bleQueue the moment a frame decodes, read
    // by engine relay/routing decisions)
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
    private var disconnectNotifyDebouncer = BLEPeerEventDebouncer()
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
    private var _gossipSyncManager: GossipSyncManager?
    var gossipSyncManager: GossipSyncManager? {
        get { serviceRefsLock.withLock { _gossipSyncManager } }
        set { serviceRefsLock.withLock { _gossipSyncManager = newValue } }
    }
    private let requestSyncManager = RequestSyncManager()
    
    // MARK: - Maintenance Timer
    
    private var maintenanceTimer: DispatchSourceTimer?  // Single timer for all maintenance tasks
    var maintenanceCounter = 0  // Track maintenance cycles
    private var maintenanceIntervalSeconds: TimeInterval = TransportConfig.bleMaintenanceInterval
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
    private let peerPublishCoalescerLock = NSLock()
    private var peerPublishCoalescer = BLEPeerPublishCoalescer()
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

    private func setPanicSuspended(_ suspended: Bool) {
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

    private func initializeBluetoothManagersIfNeeded() {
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
    
    private func restartGossipManager() {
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
        // The media wipe ran on the recovery operations' own file store; this
        // service's store still caches pre-panic receipt decisions (and a
        // callback drained during suspension may have re-read the pre-wipe
        // ledger). Drop the cache before admission reopens so the next lookup
        // rebuilds from the wiped directory.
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
    private func startMaintenanceTimer() {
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
    private func stopServicesImmediatelyForPanic() {
        shutdownRadioAndDisconnectPeripherals()
    }

    private func shutdownRadioAndDisconnectPeripherals() {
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

    private func clearEmergencySessionState() {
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

    private func privateMediaPolicyFingerprint(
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

    /// A rendezvous cell advertised by a bridge-capable peer's announce.
    func advertisedBridgeGeohash() -> String? {
        peerRegistry.advertisedBridgeGeohash()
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

    // MARK: Messaging

    private func handlePrivateMediaAdmissionExpiry(_ transferId: String) {
        // Expiry can be discovered from the BLE maintenance queue or from an
        // engine slot. Cleanup is therefore fire-and-forget; never
        // synchronously re-enter the engine.
        messageQueue.async { [weak self] in
            _ = self?.pendingNoiseSessionQueues.removeTypedPayload(transferId: transferId)
        }
        TransferProgressManager.shared.rejectBeforeStart(
            id: transferId,
            reason: String(
                localized: "content.delivery.reason.private_media_admission_expired",
                defaultValue: "Media transfer timed out before it could start",
                comment: "Failure reason when private-media admission expires before fragment scheduling"
            )
        )
    }

    func cancelTransfer(_ transferId: String) {
        // Cancellation must become visible synchronously. Scheduler/pending-
        // Noise cleanup remains asynchronous, but deferred private-media work
        // cannot pass another admission boundary after this returns.
        privateMediaTransferAdmissions.cancel(transferId)
        messageQueue.async { [weak self] in
            guard let self = self else { return }

            let pauseToken = self.outboundFragmentTransfers.scanPauseToken(for: transferId)
            switch self.outboundFragmentTransfers.cancelTransfer(transferId) {
            case let .active(id, workItems):
                workItems.forEach { $0.cancel() }
                if let pauseToken {
                    self.bleQueue.async { [weak self] in
                        self?.radio.endFragmentScanPause(token: pauseToken)
                    }
                }
                TransferProgressManager.shared.cancel(id: transferId)
                SecureLogger.debug("🛑 Cancelled transfer \(id.prefix(8))…", category: .ble)
                self.messageQueue.async { [weak self] in
                    self?.startNextPendingTransferIfNeeded()
                }

            case let .pending(id):
                TransferProgressManager.shared.cancel(id: transferId)
                SecureLogger.debug("🛑 Removed pending transfer \(id.prefix(8))… before start", category: .ble)

            case .missing:
                if self.pendingNoiseSessionQueues.removeTypedPayload(transferId: transferId) {
                    SecureLogger.debug("🛑 Removed handshake-queued transfer \(transferId.prefix(8))…", category: .ble)
                }
            }
        }
    }
    
    // Transport protocol conformance helper: simplified public message send
    func sendMessage(_ content: String, mentions: [String]) {
        // Delegate to the full API with default routing
        sendMessage(content, mentions: mentions, to: nil, messageID: nil, timestamp: nil)
    }

    func sendMessage(_ content: String, mentions: [String], messageID: String, timestamp: Date) {
        sendMessage(content, mentions: mentions, to: nil, messageID: messageID, timestamp: timestamp)
    }
    
    func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        sendPrivateMessage(content, to: peerID, messageID: messageID)
    }

    func sendFileBroadcast(_ filePacket: BitchatFilePacket, transferId: String) {
        messageQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isPanicSuspended else { return }
            guard let payload = filePacket.encode() else {
                SecureLogger.error("❌ Failed to encode file packet for broadcast", category: .ble)
                return
            }
            guard let packet = self.buildSignedBroadcastPacket(
                type: .fileTransfer,
                payload: payload,
                version: 2,
                logLabel: "file broadcast packet"
            ) else { return }

            self.markSelfBroadcastProcessed(packet)
            SecureLogger.debug("📁 Broadcasting file transfer payload bytes=\(payload.count)", category: .ble)
            self.broadcastPacket(packet, transferId: transferId)
            self.gossipSyncManager?.onPublicPacketSeen(packet)
        }
    }

    func sendFilePrivate(
        _ filePacket: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool
    ) {
        sendFilePrivate(
            filePacket,
            to: peerID,
            transferId: transferId,
            allowLegacyFallback: allowLegacyFallback,
            requiresAuthenticatedPrivateMediaReceipts: false
        )
    }

    func sendFilePrivateReceiptRetry(
        _ filePacket: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    ) {
        sendFilePrivate(
            filePacket,
            to: peerID,
            transferId: transferId,
            allowLegacyFallback: false,
            requiresAuthenticatedPrivateMediaReceipts: true
        )
    }

    private func sendFilePrivate(
        _ filePacket: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool,
        requiresAuthenticatedPrivateMediaReceipts: Bool
    ) {
        // Register before enqueueing onto messageQueue. This closes the window
        // where cancel/delete could run first, observe no scheduler state, and
        // then be followed by a deferred clear-media send.
        switch privateMediaTransferAdmissions.begin(transferId) {
        case .admitted:
            break

        case .alreadyKnown:
            SecureLogger.debug(
                "Private media admission already cancelled or duplicated for \(transferId.prefix(8))…",
                category: .security
            )
            return

        case .capacityExhausted:
            SecureLogger.warning(
                "Private media admission capacity exhausted for \(transferId.prefix(8))…",
                category: .security
            )
            TransferProgressManager.shared.rejectBeforeStart(
                id: transferId,
                reason: String(
                    localized: "content.delivery.reason.private_media_admission_full",
                    defaultValue: "Too many media transfers are waiting; try again shortly",
                    comment: "Failure reason when too many private-media transfers are awaiting admission"
                )
            )
            return
        }
        messageQueue.async { [weak self] in
            guard let self = self else { return }
            #if DEBUG
            self._test_beforePrivateMediaDeferredSend?(transferId)
            #endif
            guard !self.isPanicSuspended else {
                self.privateMediaTransferAdmissions.finish(transferId)
                return
            }
            guard self.privateMediaTransferAdmissions.isActive(transferId) else {
                self.privateMediaTransferAdmissions.finish(transferId)
                return
            }
            let targetID = peerID.toShort()
            switch self.privateMediaSendPolicy(to: targetID) {
            case .encrypted:
                break

            case .awaitingCapabilityProof:
                // The UI coordinator resolves this state before calling the
                // transport. Keep the transport guard fail-closed for direct
                // callers and for a session replacement that races the call.
                SecureLogger.warning(
                    "Private media held pending authenticated capability proof for \(targetID.id.prefix(8))…",
                    category: .security
                )
                TransferProgressManager.shared.rejectBeforeStart(
                    id: transferId,
                    reason: String(
                        localized: "content.delivery.reason.private_media_capability_unresolved",
                        defaultValue: "Could not confirm encrypted media support",
                        comment: "Failure reason when private-media capability negotiation did not resolve"
                    )
                )
                self.privateMediaTransferAdmissions.finish(transferId)
                return

            case .legacyRequiresConsent:
                guard allowLegacyFallback else {
                    SecureLogger.warning(
                        "Private media blocked pending explicit legacy-clear consent for \(targetID.id.prefix(8))…",
                        category: .security
                    )
                    TransferProgressManager.shared.rejectBeforeStart(
                        id: transferId,
                        reason: String(
                            localized: "content.delivery.reason.legacy_media_consent_required",
                            defaultValue: "Confirmation required before sending without end-to-end encryption",
                            comment: "Failure reason when a legacy private-media send lacks per-send consent"
                        )
                    )
                    self.privateMediaTransferAdmissions.finish(transferId)
                    return
                }
                // Migration path accepted by current Android and used by older
                // iOS releases: preserve the directed raw file-transfer wire
                // shape, but require the signature the receive path verifies.
                // The allow flag belongs to this invocation only and is
                // consumed here; a retry must obtain fresh user consent.
                self.sendSignedLegacyPrivateFile(
                    filePacket,
                    to: targetID,
                    transferId: transferId
                )
                return

            case .blockedDowngrade:
                SecureLogger.warning(
                    "Private media downgrade blocked for \(targetID.id.prefix(8))…",
                    category: .security
                )
                TransferProgressManager.shared.rejectBeforeStart(
                    id: transferId,
                    reason: String(
                        localized: "content.delivery.reason.private_media_downgrade_blocked",
                        defaultValue: "Encrypted media required; ask this contact to upgrade",
                        comment: "Failure reason when a peer that previously supported encrypted media appears to downgrade"
                    )
                )
                self.privateMediaTransferAdmissions.finish(transferId)
                return
            }
            if requiresAuthenticatedPrivateMediaReceipts,
               self.authenticatedPrivateMediaReceiptSessionGeneration(
                    to: targetID
               ) == nil {
                SecureLogger.warning(
                    "Private media retry blocked without current authenticated receipt support for \(targetID.id.prefix(8))…",
                    category: .security
                )
                TransferProgressManager.shared.rejectBeforeStart(
                    id: transferId,
                    reason: String(
                        localized: "content.delivery.reason.private_media_capability_unresolved",
                        defaultValue: "Could not confirm encrypted media support",
                        comment: "Failure reason when private-media capability negotiation did not resolve"
                    )
                )
                self.privateMediaTransferAdmissions.finish(transferId)
                return
            }
            guard let typedPayload = BLENoisePayloadFactory.privateFile(filePacket) else {
                SecureLogger.error("❌ Failed to encode file packet for private send", category: .ble)
                TransferProgressManager.shared.rejectBeforeStart(
                    id: transferId,
                    reason: String(localized: "content.delivery.reason.media_encoding_failed", defaultValue: "Failed to prepare media", comment: "Failure reason when private media cannot be encoded")
                )
                self.privateMediaTransferAdmissions.finish(transferId)
                return
            }
            guard self.noiseService.hasEstablishedSession(with: targetID) else {
                if requiresAuthenticatedPrivateMediaReceipts {
                    // A retry belongs to one exact authenticated generation.
                    // Never let it enter the ordinary pending queue where a
                    // bit-8-only replacement session could later flush it.
                    TransferProgressManager.shared.rejectBeforeStart(
                        id: transferId,
                        reason: String(
                            localized: "content.delivery.reason.private_media_capability_unresolved",
                            defaultValue: "Could not confirm encrypted media support",
                            comment: "Failure reason when private-media capability negotiation did not resolve"
                        )
                    )
                    self.privateMediaTransferAdmissions.finish(transferId)
                    return
                }
                let queued = onEngine {
                    self.privateMediaTransferAdmissions.withActive(transferId) {
                        self.enqueuePendingTypedPayload(
                            typedPayload,
                            transferId: transferId,
                            for: targetID
                        )
                        return true
                    } ?? false
                }
                guard queued else {
                    self.privateMediaTransferAdmissions.finish(transferId)
                    return
                }
                SecureLogger.debug("📥 Queued private file for \(targetID.id.prefix(8))… pending handshake", category: .ble)
                guard self.privateMediaTransferAdmissions.isActive(transferId) else {
                    onEngine {
                        _ = self.pendingNoiseSessionQueues.removeTypedPayload(transferId: transferId)
                    }
                    self.privateMediaTransferAdmissions.finish(transferId)
                    return
                }
                self.initiateNoiseHandshake(with: targetID)
                return
            }

            do {
                guard self.privateMediaTransferAdmissions.isActive(transferId) else {
                    self.privateMediaTransferAdmissions.finish(transferId)
                    return
                }
                let packet = try self.makeEncryptedNoisePacket(
                    typedPayload,
                    to: targetID,
                    requiresAuthenticatedPrivateMediaReceipts:
                        requiresAuthenticatedPrivateMediaReceipts
                )
                guard self.privateMediaTransferAdmissions.isActive(transferId) else {
                    self.privateMediaTransferAdmissions.finish(transferId)
                    return
                }
                SecureLogger.debug("📁 Sending encrypted private file to \(targetID.id.prefix(8))… plaintextBytes=\(typedPayload.count)", category: .ble)
                self.broadcastPacket(
                    packet,
                    transferId: transferId,
                    requiresPrivateMediaAdmission: true
                )
            } catch {
                SecureLogger.error("❌ Failed to encrypt private file for \(targetID.id.prefix(8))…: \(error)", category: .security)
                TransferProgressManager.shared.rejectBeforeStart(
                    id: transferId,
                    reason: String(localized: "content.delivery.reason.encryption_failed", comment: "Failure reason shown when a message could not be encrypted for the peer")
                )
                self.privateMediaTransferAdmissions.finish(transferId)
            }
        }
    }

    /// Compatibility-only fallback for peers that have not advertised
    /// encrypted private media. The payload is authenticated but visible to
    /// relays, matching the pre-migration behavior until those clients upgrade.
    private func sendSignedLegacyPrivateFile(
        _ filePacket: BitchatFilePacket,
        to targetID: PeerID,
        transferId: String
    ) {
        guard privateMediaTransferAdmissions.isActive(transferId) else {
            privateMediaTransferAdmissions.finish(transferId)
            return
        }
        guard let payload = filePacket.encode(),
              let recipientData = Data(hexString: targetID.id) else {
            SecureLogger.error("❌ Failed to encode legacy private file transfer", category: .ble)
            TransferProgressManager.shared.rejectBeforeStart(
                id: transferId,
                reason: String(localized: "content.delivery.reason.media_encoding_failed", defaultValue: "Failed to prepare media", comment: "Failure reason when private media cannot be encoded")
            )
            privateMediaTransferAdmissions.finish(transferId)
            return
        }

        let unsigned = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: myPeerIDData,
            recipientID: recipientData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: messageTTL,
            version: 2
        )
        guard let signed = noiseService.signPacket(unsigned) else {
            SecureLogger.error("❌ Failed to sign legacy private file transfer", category: .security)
            TransferProgressManager.shared.rejectBeforeStart(
                id: transferId,
                reason: String(localized: "content.delivery.reason.media_signing_failed", defaultValue: "Failed to authenticate media", comment: "Failure reason when a legacy private-media packet cannot be signed")
            )
            privateMediaTransferAdmissions.finish(transferId)
            return
        }

        // Signing can be non-trivial; cancellation that won while it ran must
        // still prevent the clear payload from reaching the broadcast path.
        guard privateMediaTransferAdmissions.isActive(transferId) else {
            privateMediaTransferAdmissions.finish(transferId)
            return
        }

        SecureLogger.warning(
            "📁 Sending signed legacy private file to \(targetID.id.prefix(8))…; peer has not advertised E2E media",
            category: .security
        )
        broadcastPacket(
            signed,
            transferId: transferId,
            requiresPrivateMediaAdmission: true
        )
    }

    
    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {
        let payload = BLENoisePayloadFactory.readReceipt(originalMessageID: receipt.originalMessageID)
        sendOrQueueNoisePayload(
            payload,
            to: peerID,
            initiateOnlyIfReachable: true,
            logLabel: "READ receipt id=\(receipt.originalMessageID.prefix(8))…"
        )
    }
    
    private func acceptedIngressContext(
        for packet: BitchatPacket,
        claimedSenderID: PeerID,
        boundPeerID: PeerID?,
        linkDescription: String
    ) -> BLEIngressPacketContext? {
        switch BLEIngressPacketGuard.evaluate(
            packet: packet,
            claimedSenderID: claimedSenderID,
            boundPeerID: boundPeerID,
            localPeerID: myPeerID,
            directAnnounceTTL: messageTTL,
            isValidSyncResponse: { [requestSyncManager] peerID in
                requestSyncManager.isValidResponse(from: peerID, isRSR: true)
            }
        ) {
        case .success(let context):
            if packet.isRSR {
                logValidRSR(from: context.validationPeerID)
            }
            return context
        case .failure(.selfLoopback):
            logSelfLoopback(packetType: packet.type, linkDescription: linkDescription)
            return nil
        case .failure(.directSenderMismatch(let boundPeerID, let claimedSenderID)):
            SecureLogger.warning("🚫 SECURITY: Sender ID spoofing attempt detected! \(linkDescription) claimed to be \(claimedSenderID.id.prefix(8))… but is bound to \(boundPeerID.id.prefix(8))…", category: .security)
            return nil
        case .failure(.foreignRequestSync):
            return nil
        case .failure(.invalidRSR(let peerID)):
            SecureLogger.warning("Invalid or unsolicited RSR packet from \(peerID.id.prefix(8))… - rejecting", category: .security)
            return nil
        case .failure(.timestampSkew(let peerID, let skewMs, let maxSkewMs)):
            SecureLogger.warning("Packet timestamp skewed by \(skewMs)ms (max \(maxSkewMs)ms) from \(peerID.id.prefix(8))…", category: .security)
            return nil
        }
    }

    func isAcceptedIngressPayload(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        switch BLEIngressPacketGuard.validatePayload(
            packet,
            from: peerID,
            isValidSyncResponse: { [requestSyncManager] peerID in
                requestSyncManager.isValidResponse(from: peerID, isRSR: true)
            }
        ) {
        case .success:
            if packet.isRSR {
                logValidRSR(from: peerID)
            }
            return true
        case .failure(.invalidRSR(let peerID)):
            SecureLogger.warning("Invalid or unsolicited RSR packet from \(peerID.id.prefix(8))… - rejecting", category: .security)
            return false
        case .failure(.timestampSkew(let peerID, let skewMs, let maxSkewMs)):
            SecureLogger.warning("Packet timestamp skewed by \(skewMs)ms (max \(maxSkewMs)ms) from \(peerID.id.prefix(8))…", category: .security)
            return false
        case .failure(.selfLoopback), .failure(.directSenderMismatch), .failure(.foreignRequestSync):
            return false
        }
    }

    private func logValidRSR(from peerID: PeerID) {
        guard logRateLimiter.shouldLog(key: "valid-rsr:\(peerID.id)") else { return }
        SecureLogger.debug("Valid RSR packet from \(peerID.id.prefix(8))… - skipping past-timestamp check", category: .security)
    }

    private func logSelfLoopback(packetType: UInt8, linkDescription: String) {
        guard logRateLimiter.shouldLog(
            key: "self-loopback:\(packetType)",
            minimumInterval: 30
        ) else { return }
        SecureLogger.debug("↩️ Dropping BLE self-loopback packet type \(packetType) from \(linkDescription)", category: .ble)
    }

    func recordIngressIfNew(
        messageID: String,
        link: BLEIngressLinkID,
        peerID: PeerID
    ) -> Bool {
        ingressLinks.recordIfNew(
            messageID: messageID,
            link: link,
            peerID: peerID,
            lifetime: TransportConfig.bleIngressRecordLifetimeSeconds
        )
    }

    func signedSenderDisplayName(for packet: BitchatPacket, from peerID: PeerID) -> String? {
        guard let signature = packet.signature,
              let packetData = packet.toBinaryDataForSigning() else {
            return nil
        }

        let candidates = identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
        for candidate in candidates {
            guard let signingKey = candidate.signingPublicKey,
                  noiseService.verifySignature(signature, for: packetData, publicKey: signingKey) else {
                continue
            }

            if let social = identityManager.getSocialIdentity(for: candidate.fingerprint) {
                return social.localPetname ?? social.claimedNickname
            }

            return BLEPeerSenderDisplayName.anonymousNickname(for: peerID)
        }

        return nil
    }

    // MARK: - Archived public messages ("heard here earlier")

    func purgeArchivedPublicMessages(from peerID: PeerID) {
        gossipSyncManager?.removePublicMessages(from: peerID)
    }

    /// Clearing the mesh timeline erases the archive behind it, so the cleared
    /// history is gone from disk rather than merely hidden from the timeline.
    func purgeAllArchivedPublicMessages() {
        gossipSyncManager?.removeAllPublicMessages()
    }

    func collectArchivedPublicMessages(completion: @escaping @MainActor ([ArchivedPublicMessage]) -> Void) {
        guard let generation = capturePanicLifecycleGeneration() else {
            return
        }
        guard let sync = gossipSyncManager else {
            notifyUI { [weak self] in
                guard let self,
                      self.isCurrentPanicLifecycleGeneration(generation) else {
                    return
                }
                completion([])
            }
            return
        }
        sync.collectPublicMessagePackets { [weak self] packets in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(generation) else {
                return
            }
            // Signature verification and registry lookups run on messageQueue
            // like the live receive path.
            self.messageQueue.async { [self] in
                guard self.isCurrentPanicLifecycleGeneration(generation) else {
                    return
                }
                let decoded = packets
                    .compactMap { self.decodeArchivedPublicMessage($0) }
                    .sorted { $0.timestamp < $1.timestamp }
                self.notifyUI { [weak self] in
                    guard let self,
                          self.isCurrentPanicLifecycleGeneration(generation) else {
                        return
                    }
                    completion(decoded)
                }
            }
        }
    }

    private func decodeArchivedPublicMessage(_ packet: BitchatPacket) -> ArchivedPublicMessage? {
        guard packet.type == MessageType.message.rawValue,
              let content = String(data: packet.payload, encoding: .utf8)?.trimmedOrNilIfEmpty
        else { return nil }
        let senderPeerID = PeerID(hexData: packet.senderID)
        let peers = peerRegistry.snapshotByID
        // Archived senders are usually long gone, so the signature-derived
        // identity is the best shot at a name; a live registry entry is
        // next; anonymous fallback matches the live path.
        let nickname = signedSenderDisplayName(for: packet, from: senderPeerID)
            ?? BLEPeerSenderDisplayName.resolveKnownPeer(
                peerID: senderPeerID,
                localPeerID: myPeerID,
                localNickname: myNickname,
                peers: peers,
                allowConnectedUnverified: false
            )
            ?? BLEPeerSenderDisplayName.anonymousNickname(for: senderPeerID)
        return ArchivedPublicMessage(
            packetIdHex: PacketIdUtil.computeId(packet).hexEncodedString(),
            senderPeerID: senderPeerID,
            senderNickname: nickname,
            content: content,
            timestamp: Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000)
        )
    }

    private func handleFileTransfer(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        fileTransferHandler.handle(packet, from: peerID)
    }

    /// Builds the file-transfer handler environment. All queue hops stay here
    /// so `BLEFileTransferHandler` remains queue-agnostic and synchronously
    /// testable.
    private func makeFileTransferHandlerEnvironment() -> BLEFileTransferHandlerEnvironment {
        BLEFileTransferHandlerEnvironment(
            localPeerID: { [weak self] in
                self?.myPeerID ?? PeerID(str: "")
            },
            localNickname: { [weak self] in
                self?.myNickname ?? ""
            },
            peersSnapshot: { [weak self] in
                guard let self = self else { return [:] }
                return self.peerRegistry.snapshotByID
            },
            verifyPacketSignature: { [weak self] packet, signingPublicKey in
                self?.noiseService.verifyPacketSignature(packet, publicKey: signingPublicKey) ?? false
            },
            localSigningPublicKey: { [weak self] in
                self?.noiseService.getSigningPublicKeyData() ?? Data()
            },
            signedSenderDisplayName: { [weak self] packet, peerID in
                self?.signedSenderDisplayName(for: packet, from: peerID)
            },
            trackPacketSeen: { [weak self] packet in
                self?.gossipSyncManager?.onPublicPacketSeen(packet)
            },
            enforceStorageQuota: { [weak self] reservingBytes, isPrivate in
                self?.incomingFileStore.enforceQuota(reservingBytes: reservingBytes, isPrivate: isPrivate)
            },
            saveIncomingFile: { [weak self] data, preferredName, subdirectory, fallbackExtension, defaultPrefix in
                self?.incomingFileStore.save(
                    data: data,
                    preferredName: preferredName,
                    subdirectory: subdirectory,
                    fallbackExtension: fallbackExtension,
                    defaultPrefix: defaultPrefix
                )
            },
            privateMediaReceiptState: { [weak self] messageID in
                self?.incomingFileStore.privateMediaReceiptState(
                    messageID: messageID
                ) ?? .unavailable
            },
            commitPrivateMediaFile: { [weak self] messageID, storedURL in
                self?.incomingFileStore.commitPrivateMediaFile(
                    messageID: messageID,
                    storedURL: storedURL
                ) ?? false
            },
            removeIncomingFile: { [weak self] storedURL in
                self?.incomingFileStore.removeIncomingFile(at: storedURL)
            },
            beginPendingDelivery: { [weak self] storedURL in
                self?.incomingFileStore.beginPendingDelivery(at: storedURL)
            },
            finishPendingDelivery: { [weak self] storedURL in
                self?.incomingFileStore.finishPendingDelivery(at: storedURL)
            },
            isPrivateMediaSenderBlocked: { [weak self] peerID in
                guard let self else { return false }
                let senderStaticKey = self.noiseService.getPeerPublicKeyData(peerID)
                    ?? onEngine {
                        self.peerRegistry.info(for: peerID)?.noisePublicKey
                    }
                guard let senderStaticKey else { return false }
                return self.identityManager.isBlocked(
                    fingerprint: senderStaticKey.sha256Fingerprint()
                )
            },
            updatePeerLastSeen: { [weak self] peerID in
                self?.updatePeerLastSeen(peerID)
            },
            acknowledgePrivateMedia: { [weak self] messageID, peerID in
                guard let self,
                      let senderStaticKey = self.noiseService.getPeerPublicKeyData(peerID),
                      !self.identityManager.isBlocked(
                        fingerprint: senderStaticKey.sha256Fingerprint()
                      ) else {
                    return
                }
                self.sendDeliveryAck(for: messageID, to: peerID)
            },
            deliverMessage: { [weak self] message, shouldDeliver, completion, finalization in
                self?.emitTransportEvent(
                    .messageReceived(message),
                    shouldDeliver: shouldDeliver,
                    completion: completion,
                    finalization: finalization
                )
            }
        )
    }
    
    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        SecureLogger.debug("🔔 sendFavoriteNotification peer=\(peerID.id.prefix(8))… isFavorite=\(isFavorite)", category: .ble)
        
        // Include a cryptographically bound Nostr identity bundle on [FAVORITED]
        // so the mesh peer can verify our npub belongs to our Noise static key
        // (backwards-compatible with 1.x parsers reading parts[1]).
        var content = isFavorite ? "[FAVORITED]" : "[UNFAVORITED]"
        var includesNostrIdentity = false
        
        if let myNostrIdentity = try? idBridge.getCurrentNostrIdentity() {
            if isFavorite,
               let signedInvite = FriendInvite.makeSigned(
                   nickname: myNickname,
                   noisePublicKey: noiseStaticPublicKeyData(),
                   signingPublicKey: noiseSigningPublicKeyData(),
                   nostrIdentity: myNostrIdentity
               ) {
                content = signedInvite.favoriteAcceptancePayload()
            } else {
                content += ":" + myNostrIdentity.npub
            }
            includesNostrIdentity = true
            SecureLogger.debug("📝 Favorite notification includes Nostr npub=\(myNostrIdentity.npub.prefix(16))…", category: .ble)
        }
        
        SecureLogger.debug("📤 Sending favorite notification to \(peerID.id.prefix(8))… isFavorite=\(isFavorite) includesNostrIdentity=\(includesNostrIdentity)", category: .ble)
        sendPrivateMessage(content, to: peerID, messageID: UUID().uuidString)
    }
    
    func sendBroadcastAnnounce() {
        sendAnnounce()
    }
    
    func sendDeliveryAck(for messageID: String, to peerID: PeerID) {
        let payload = BLENoisePayloadFactory.delivered(messageID: messageID)
        sendOrQueueNoisePayload(
            payload,
            to: peerID,
            initiateOnlyIfReachable: true,
            logLabel: "DELIVERED ack"
        )
    }

    /// Verifies a packet's signature against the claimed sender's live
    /// registry signing key or persisted identity cache.
    func verifyKnownPeerSignature(
        for packet: BitchatPacket,
        peerID: PeerID,
        peersSnapshot: [PeerID: BLEPeerInfo]? = nil
    ) -> (verifiedViaRegistry: Bool, signedDisplayName: String?) {
        let registrySigningKey = peersSnapshot?[peerID]?.signingPublicKey
            ?? peerRegistry.info(for: peerID)?.signingPublicKey
        if let registrySigningKey,
           noiseService.verifyPacketSignature(packet, publicKey: registrySigningKey) {
            return (true, nil)
        }
        return (false, signedSenderDisplayName(for: packet, from: peerID))
    }

    /// Accept a leave only when the claimed sender proves possession of the
    /// signing key bound by a verified announce. The persisted identity cache
    /// keeps delayed/relayed leaves verifiable after the live registry entry
    /// has aged out.
    private func handleLeave(_ packet: BitchatPacket, from peerID: PeerID) -> Bool {
        let auth = verifyKnownPeerSignature(for: packet, peerID: peerID)
        guard auth.verifiedViaRegistry || auth.signedDisplayName != nil else {
            SecureLogger.warning(
                "🚫 Dropping leave with missing/invalid signature for claimed sender \(peerID.id.prefix(8))…",
                category: .security
            )
            return false
        }

        // A valid departure retires transport state too; otherwise
        // canDeliverSecurely could remain true for a peer we just removed.
        clearNoiseSession(for: peerID)
        _ = linkAuth.retireLinks(ownedBy: peerID)
        // Remove the peer when they leave
        peerRegistry.mutate { _ = $0.remove(peerID) }
        // Remove any stored announcement for sync purposes
        gossipSyncManager?.removeAnnouncementForPeer(peerID)
        // Send on main thread
        notifyUI { [weak self] in
            guard let self = self else { return }
            
            // Get current peer list (after removal)
            let currentPeerIDs = self.peerRegistry.peerIDs
            
            self.deliverTransportEvent(.peerDisconnected(peerID))
            self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
        }
        return true
    }
    func sendAnnounce(forceSend: Bool = false) {
        guard !isPanicSuspended else { return }
        // Announce construction reads the replaceable Noise service and several
        // related state snapshots. Serialize the whole operation with identity
        // rotation instead of letting CoreBluetooth and maintenance callbacks
        // execute it directly on their own queues.
        messageQueue.async { [weak self] in
            self?.sendAnnounceNow(forceSend: forceSend)
        }
    }

    func sendAnnounceNow(forceSend: Bool) {
        // Re-check on the serialized queue: a panic suspend may have started
        // after this announce was scheduled but before it runs.
        guard !isPanicSuspended else { return }
        // Throttle announces to prevent flooding
        if !announceThrottle.shouldSend(force: forceSend, now: Date()) {
            return
        }

        // Reduced logging - only log errors, not every announce
        
        // Create announce payload with both noise and signing public keys
        let noisePub = noiseService.getStaticPublicKeyData()  // For noise handshakes and peer identification
        let signingPub = noiseService.getSigningPublicKeyData()  // For signature verification
        
        let connectedPeerIDs = peerRegistry.connectedRoutingData
        let localIdentity = localIdentityState.snapshot()
        let advertisedCapabilities = localIdentity.advertisedCapabilities
        let advertisedBridgeCell = localIdentity.advertisedBridgeGeohash
        let announcement = AnnouncementPacket(
            nickname: localIdentity.nickname,
            noisePublicKey: noisePub,
            signingPublicKey: signingPub,
            directNeighbors: connectedPeerIDs,
            capabilities: advertisedCapabilities,
            bridgeGeohash: advertisedBridgeCell
        )
        
        guard let payload = announcement.encode() else {
            SecureLogger.error("❌ Failed to encode announce packet", category: .ble)
            return
        }
        
        // Create packet with signature using the noise private key
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: localIdentity.peerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil, // Will be set by signPacket below
            ttl: messageTTL
        )
        
        // Sign the packet using the noise private key
        guard let signedPacket = noiseService.signPacket(packet) else {
            SecureLogger.error("❌ Failed to sign announce packet", category: .security)
            return
        }
        
        broadcastPacket(signedPacket)
        // Ensure our own announce is included in sync state
        gossipSyncManager?.onPublicPacketSeen(signedPacket)

        // Keep our prekey bundle riding alongside presence (throttled; the
        // send is a no-op when the bundle was refreshed recently).
        sendPrekeyBundle()
    }

    // MARK: QR Verification over Noise
    
    // MARK: Private Groups

    /// Sends creator-signed group state (invite) 1:1 over the Noise session,
    /// queueing behind a handshake when none is established yet.
    func sendGroupInvite(_ statePayload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .groupInvite, data: statePayload).encode(), to: peerID)
    }

    /// Sends creator-signed group state (key rotation / roster update) 1:1
    /// over the Noise session.
    func sendGroupKeyUpdate(_ statePayload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .groupKeyUpdate, data: statePayload).encode(), to: peerID)
    }

    /// Sends a signed Nostr route binding payload over the Noise session once
    /// mutual 1:1 DM consent exists, enabling seamless Nostr fallback.
    func sendNostrRouteExchange(_ payload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .nostrRouteExchange, data: payload).encode(), to: peerID)
    }

    /// Broadcasts a sealed group message (MessageType 0x25) like a public
    /// message: fire-and-flood with gossip-sync backfill. The outer packet is
    /// intentionally unsigned — receivers authenticate the sender's Ed25519
    /// signature inside the ciphertext, which still verifies for backfilled
    /// copies long after the sender's announce has expired.
    func broadcastGroupMessage(_ envelope: Data) {
        guard !envelope.isEmpty else { return }
        messageQueue.async { [weak self] in
            guard let self else { return }
            let packet = BitchatPacket(
                type: MessageType.groupMessage.rawValue,
                senderID: self.myPeerIDData,
                recipientID: nil,
                timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
                payload: envelope,
                signature: nil,
                ttl: self.messageTTL
            )
            self.markSelfBroadcastProcessed(packet)
            self.broadcastPacket(packet)
            self.gossipSyncManager?.onPublicPacketSeen(packet)
        }
    }

    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        let payload = VerificationService.shared.buildVerifyChallenge(noiseKeyHex: noiseKeyHex, nonceA: nonceA)
        sendNoisePayload(payload, to: peerID)
    }

    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        guard let payload = VerificationService.shared.buildVerifyResponse(noiseKeyHex: noiseKeyHex, nonceA: nonceA) else { return }
        sendNoisePayload(payload, to: peerID)
    }

    // MARK: Vouching over Noise

    func sendVouchAttestations(_ payload: Data, to peerID: PeerID) {
        sendNoisePayload(NoisePayload(type: .vouch, data: payload).encode(), to: peerID)
    }

    // MARK: Live Voice (PTT)

    /// Sends one live voice-burst packet inside the Noise session. Unlike
    /// `sendNoisePayload` this never queues behind a handshake: live audio is
    /// only useful now, so without an established session frames are dropped.
    func sendVoiceFrame(_ burstContent: Data, to peerID: PeerID) {
        messageQueue.async { [weak self] in
            guard let self else { return }
            guard self.noiseService.hasEstablishedSession(with: peerID) else {
                SecureLogger.debug("PTT: dropping voice frame — no established session with \(peerID.id.prefix(8))…", category: .ble)
                return
            }
            do {
                let typedPayload = NoisePayload(type: .voiceFrame, data: burstContent).encode()
                self.broadcastPacket(try self.makeEncryptedNoisePacket(typedPayload, to: peerID))
            } catch {
                SecureLogger.error("Failed to send voice frame: \(error)", category: .ble)
            }
        }
    }

    /// Broadcasts one live voice-burst packet to the public mesh, signed like
    /// a public message so receivers can authenticate the talker. Ephemeral:
    /// never tracked for gossip sync (stale audio is worthless to replay).
    func sendVoiceFrameBroadcast(_ burstContent: Data) {
        guard !burstContent.isEmpty else { return }
        messageQueue.async { [weak self] in
            guard let self,
                  let signedPacket = self.buildSignedBroadcastPacket(
                    type: .voiceFrame,
                    payload: burstContent,
                    logLabel: "voice frame"
                  ) else { return }
            self.markSelfBroadcastProcessed(signedPacket)
            self.broadcastPacket(signedPacket)
        }
    }

    func addPeerAuthenticatedObserver(_ handler: @escaping (PeerID, String) -> Void) {
        externalNoiseCallbacksLock.lock()
        externalPeerAuthenticatedHandlers.append(handler)
        externalNoiseCallbacksLock.unlock()
        // Appends to the encryption service's handler array, so this never
        // displaces the callbacks installed by installNoiseSessionCallbacks.
        noiseService.addOnPeerAuthenticatedHandler(handler)
    }
}


// MARK: - Private Helpers

enum TransportEventDeliveryOutcome: Equatable {
    /// A synchronous sink inserted the message and revalidation succeeded.
    case accepted
    /// A supported plain delegate was invoked, but insertion cannot be
    /// confirmed synchronously.
    case invokedUnconfirmed
    /// No sink accepted the event, or receipt revalidation rejected it.
    case rejected
}

extension BLEService {
    
    /// Notify UI on the MainActor to satisfy Swift concurrency isolation
    func notifyUI(_ block: @escaping @MainActor () -> Void) {
        // Capture the panic lifecycle before queueing the MainActor hop. A
        // receive callback can enqueue UI delivery immediately before panic
        // clears application state; rechecking here prevents that stale work
        // from repopulating the wiped conversation store afterward.
        guard let generation = capturePanicLifecycleGeneration() else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(generation) else {
                return
            }
            block()
        }
    }

    func emitTransportEvent(
        _ event: TransportEvent,
        shouldDeliver: (() -> Bool)? = nil,
        completion: (() -> Void)? = nil,
        finalization: ((TransportEventDeliveryOutcome) -> Void)? = nil
    ) {
        guard let generation = capturePanicLifecycleGeneration() else {
            Task { @MainActor in
                finalization?(.rejected)
            }
            return
        }
        Task { @MainActor [weak self] in
            var outcome = TransportEventDeliveryOutcome.rejected
            defer { finalization?(outcome) }
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(generation),
                  shouldDeliver?() ?? true else {
                return
            }
            switch self.deliverTransportEvent(event) {
            case .rejected:
                return
            case .invokedUnconfirmed:
                outcome = .invokedUnconfirmed
                return
            case .accepted:
                break
            }
            guard self.isCurrentPanicLifecycleGeneration(generation),
                  shouldDeliver?() ?? true else {
                return
            }
            outcome = .accepted
            completion?()
        }
    }

    /// Delivers a transport event to the installed delegates and reports
    /// whether acceptance was confirmed.
    ///
    /// For `.messageReceived`, returns `true` only when a
    /// `SynchronousMessageTransportEventDelegate` synchronously confirmed
    /// acceptance of the message (duplicates count as accepted). Returns
    /// `false` when acceptance cannot be confirmed: the sink blocked the
    /// message, the content was empty, or only a non-synchronous delegate is
    /// installed so delivery happens without confirmation. Downstream logic
    /// MUST NOT treat `false` as safe to acknowledge — a `false` return
    /// means do not ACK.
    ///
    /// For all other events, returns `true` when any delegate received the
    /// event and `false` when no delegate is installed.
    @MainActor
    @discardableResult
    func deliverTransportEvent(
        _ event: TransportEvent
    ) -> TransportEventDeliveryOutcome {
        guard let eventDelegate else { return .rejected }
        if case .messageReceived(let message) = event {
            if let synchronousDelegate =
                eventDelegate as? SynchronousMessageTransportEventDelegate {
                return synchronousDelegate
                    .didReceiveTransportMessageSynchronously(message)
                    ? .accepted
                    : .rejected
            }
            eventDelegate.didReceiveTransportEvent(event)
            return .invokedUnconfirmed
        }

        eventDelegate.didReceiveTransportEvent(event)
        return .accepted
    }

    func logBluetoothStatus(_ context: String) {
        scheduleBluetoothStatusSample(after: 0, context: context)
    }

    private func scheduleBluetoothStatusSample(after delay: TimeInterval, context: String) {
        #if DEBUG
        #if os(iOS)
        // Sample the main-actor background budget first (async hop, never a
        // sync wait), then log from bleQueue off the cache — bleQueue must
        // never block on main (see captureBluetoothStatus).
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.refreshCachedBackgroundTimeRemaining()
            self.bleQueue.async { self.captureBluetoothStatus(context: context) }
        }
        #else
        bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.captureBluetoothStatus(context: context)
        }
        #endif
        #endif
    }

    #if DEBUG && os(iOS)
    /// Main thread only (reads main-actor UIApplication state).
    private func refreshCachedBackgroundTimeRemaining() {
        dispatchPrecondition(condition: .onQueue(.main))
        let seconds = UIApplication.shared.backgroundTimeRemaining
        backgroundTimeLock.lock()
        _cachedBackgroundTimeRemaining = seconds
        backgroundTimeLock.unlock()
    }
    #endif

    #if DEBUG
    private func captureBluetoothStatus(context: String) {
        assert(DispatchQueue.getSpecific(key: bleQueueKey) != nil, "captureBluetoothStatus must run on bleQueue")

        let centralState = centralManager?.state ?? .unknown
        let isScanning = centralManager?.isScanning ?? false
        let peripheralState = peripheralManager?.state ?? .unknown
        let isAdvertising = peripheralManager?.isAdvertising ?? false

        let candidateCount = radio.candidateCount
        let peerSummary = peerRegistry.read {
            (
                connected: $0.connectedCount,
                known: $0.count,
                candidates: candidateCount
            )
        }

        #if os(iOS)
        // INVARIANT: bleQueue must NEVER sync-dispatch to the main thread.
        // The main actor sync-waits on bleQueue along the send paths
        // (readLinkState), so a main.sync here completes an ABBA deadlock —
        // field-verified as a permanent freeze when a courier-drop storm put
        // an ack send (main → bleQueue.sync) up against a status capture
        // (bleQueue → main.sync). backgroundTimeRemaining is main-actor
        // state, so it is sampled on main and cached.
        let backgroundSeconds = cachedBackgroundTimeRemaining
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
            "📊 BLE status [\(context)]: phase=\(appPhase) central=\(centralState) scanning=\(isScanning) peripheral=\(peripheralState) advertising=\(isAdvertising) connected=\(peerSummary.connected) known=\(peerSummary.known) candidates=\(peerSummary.candidates)\(backgroundDescriptor)",
            category: .ble
        )
    }
    #endif

    func routingData(for peerID: PeerID) -> Data? {
        peerID.toShort().routingData
    }

    func refreshLocalTopology() {
        meshTopology.updateNeighbors(for: myPeerIDData, neighbors: peerRegistry.connectedRoutingData)
    }

    func computeRoute(to peerID: PeerID) -> [Data]? {
        // Version-gated: every hop and the recipient must have been observed
        // speaking v2, since a v1-only node drops v2 frames on decode.
        meshTopology.computeRoute(
            from: myPeerIDData,
            to: routingData(for: peerID),
            maxHops: TransportConfig.bleSourceRouteMaxIntermediateHops,
            requiringVersion: 2
        )
    }

    func applyRouteIfAvailable(_ packet: BitchatPacket, to recipient: PeerID) -> BitchatPacket {
        let now = Date()
        let route = BLESourceRouteOriginationPolicy.route(
            for: packet,
            to: recipient,
            localPeerIDData: myPeerIDData,
            isRecipientConnected: { self.isPeerConnected($0) },
            shouldAttemptRoute: { peer in
                onEngine {
                    self.sourceRouteFailures.shouldAttemptRoute(to: peer, now: now)
                }
            },
            computeRoute: { self.computeRoute(to: $0) }
        )
        guard let route else { return packet }
        // Create new packet with route applied and version upgraded to 2
        let routedPacket = BitchatPacket(
            type: packet.type,
            senderID: packet.senderID,
            recipientID: packet.recipientID,
            timestamp: packet.timestamp,
            payload: packet.payload,
            signature: nil, // Will be re-signed below
            ttl: packet.ttl,
            version: 2,
            route: route
        )
        // Re-sign the packet since route and version changed
        guard let signedPacket = noiseService.signPacket(routedPacket) else {
            SecureLogger.error("❌ Failed to re-sign packet with route", category: .security)
            return packet // Return original packet if signing fails
        }
        onEngine {
            sourceRouteFailures.noteRoutedSend(to: recipient, now: now)
        }
        return signedPacket
    }

    func routingPeer(from data: Data) -> PeerID? {
        PeerID(routingData: data)
    }

    // MARK: Link capability snapshots
    // Physical link state is bleQueue-owned; the engine (and main) may
    // sync-read it here. The bindings half of a combined view comes from
    // the engine-owned identity domain directly.

    func readLinkState<T>(_ body: (BLELinkStateStore) -> T) -> T {
        if DispatchQueue.getSpecific(key: bleQueueKey) != nil {
            return body(linkStateStore)
        } else {
            return bleQueue.sync { body(linkStateStore) }
        }
    }

    /// Snapshots both physical link tables and the peripheral characteristic in
    /// a single `bleQueue.sync` hop alongside the engine's central-UUID bindings.
    /// Engine-confined.
    func snapshotAllLinks() -> (
        peripheralStates: [BLEPeripheralLinkState],
        centralSnapshot: BLESubscribedCentralSnapshot,
        characteristic: CBMutableCharacteristic?
    ) {
        let (peripherals, centrals, localCharacteristic) = readLinkState {
            ($0.peripheralStates, $0.subscribedCentrals, self.characteristic)
        }
        return (
            peripheralStates: peripherals,
            centralSnapshot: BLESubscribedCentralSnapshot(
                centrals: centrals,
                peerIDsByCentralUUID: linkBindings.centralPeersByUUID
            ),
            characteristic: localCharacteristic
        )
    }

    /// Snapshots a single peer's preferred peripheral and subscribed central
    /// in a single `bleQueue.sync` hop. Engine-confined.
    func snapshotDirectLinks(for peerID: PeerID) -> (peripheralState: BLEPeripheralLinkState?, central: CBCentral?) {
        let preferredPeripheralUUID = linkBindings.preferredPeripheralUUID(for: peerID)
        let centralPeerBindings = linkBindings.centralPeersByUUID
        let (peripheralState, centrals) = readLinkState { store in
            (
                preferredPeripheralUUID.flatMap { store.state(forPeripheralID: $0) },
                store.subscribedCentrals
            )
        }
        let centralSnapshot = BLESubscribedCentralSnapshot(
            centrals: centrals,
            peerIDsByCentralUUID: centralPeerBindings
        )
        return (peripheralState, centralSnapshot.central(for: peerID))
    }
    
    // MARK: Helpers: IDs, selection, and write backpressure
    
    func writeOrEnqueue(_ data: Data, to peripheral: CBPeripheral, characteristic: CBCharacteristic, priority: BLEOutboundWritePriority) {
        // BLE operations run on bleQueue; keep queue affinity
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
    /// peripheral's bounded retry queue. Unlike `writeOrEnqueue`, the return
    /// value distinguishes a retained queue item from one rejected or trimmed
    /// immediately, which lets durable courier state commit truthfully.
    ///
    /// The authenticated-link eligibility check runs on the engine (which
    /// owns bindings and rebinds, so it is serialized against identity
    /// changes by construction); only the physical admission hops to
    /// `bleQueue`.
    func writeOrEnqueueIfAccepted(
        _ data: Data,
        to peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        priority: BLEOutboundWritePriority,
        requiredAuthenticatedPeer: PeerID?
    ) -> Bool {
        let uuid = peripheral.identifier.uuidString
        if let peerID = requiredAuthenticatedPeer {
            let link = BLEIngressLinkID.peripheral(uuid)
            guard linkBindings.peer(forPeripheralID: uuid) == peerID,
                  linkAuth.isAuthenticated(link, for: peerID) else {
                return false
            }
        }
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

        if DispatchQueue.getSpecific(key: bleQueueKey) != nil {
            return accept()
        }
        return bleQueue.sync(execute: accept)
    }

    func drainPendingWrites(for peripheral: CBPeripheral) {
        let uuid = peripheral.identifier.uuidString
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isPanicSuspended else { return }
            guard let state = self.linkStateStore.state(forPeripheralID: uuid), let ch = state.characteristic else { return }

            let itemsToSend = self.pendingPeripheralWrites.takeAll(for: uuid)
            guard !itemsToSend.isEmpty else { return }

            // Send as many as possible
            var sent = 0
            for item in itemsToSend {
                if peripheral.canSendWriteWithoutResponse {
                    peripheral.writeValue(item.data, for: ch, type: .withoutResponse)
                    sent += 1
                } else {
                    break
                }
            }

            // Re-enqueue any items that couldn't be sent (maintaining order)
            let unsent = Array(itemsToSend.dropFirst(sent))
            if !unsent.isEmpty {
                self.pendingPeripheralWrites.prepend(unsent, for: uuid)
            }
        }
    }

    /// Periodically try to drain pending notifications as a backup mechanism
    func drainPendingNotificationsIfPossible() {
        guard !pendingNotifications.isEmpty else { return }
        drainPendingNotifications(logPrefix: "🔄 Periodic drain: sent")
    }

    /// Periodically try to drain pending writes for all connected peripherals
    func drainAllPendingWrites() {
        guard !pendingPeripheralWrites.isEmpty else { return }
        let uuids = pendingPeripheralWrites.peripheralIDs
        for uuid in uuids {
            guard let state = linkStateStore.state(forPeripheralID: uuid), state.isConnected else { continue }
            drainPendingWrites(for: state.peripheral)
        }
    }

    // MARK: Application State Handlers (iOS)

    #if os(iOS)
    @objc private func appDidBecomeActive() {
        isAppActive = true
        #if DEBUG
        refreshCachedBackgroundTimeRemaining()
        #endif
        // Restart scanning and refresh link-layer state on bleQueue so
        // BLERadioController state stays strictly bleQueue-confined.
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.radio.restartScanning()
            self.radio.cancelStalePendingConnects()
            self.updateMaintenanceCadence(isIdle: false)
        }
        logBluetoothStatus("became-active")
        scheduleBluetoothStatusSample(after: 5.0, context: "active-5s")
        // No Local Name; nothing to refresh for advertising policy
    }

    @objc private func appDidEnterBackground() {
        isAppActive = false
        #if DEBUG
        refreshCachedBackgroundTimeRemaining()
        #endif
        // Stop foreground duty-cycle timer; background scanning uses OS coalescing.
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.radio.stopDutyCycle()
            self.radio.restartScanning()
            let hasNoPeers = self.peerRegistry.read(\.isEmpty)
            let isIdle = self.isCompletelyIdle(
                hasActiveLinks: self.linkStateStore.hasActiveLinks,
                hasNoPeers: hasNoPeers
            )
            self.updateMaintenanceCadence(isIdle: isIdle)
        }
        radio.armPendingBackgroundConnects()
        // Backgrounding may precede a kill; flush the public-history archive
        // outside its 30s maintenance cadence.
        gossipSyncManager?.persistNow()
        logBluetoothStatus("entered-background")
        scheduleBluetoothStatusSample(after: 15.0, context: "background-15s")
        // No Local Name; nothing to refresh for advertising policy
    }
    #endif
    
    // MARK: Private Message Handling

    private func reportPrivateMessageEncodingFailure(content: String, messageID: String) {
        let reason = PrivateMessagePacket.contentFitsOnWire(content)
            ? String(localized: "content.delivery.reason.send_error", comment: "Failure reason for a generic send error")
            : String(localized: "content.delivery.reason.too_long", defaultValue: "message too long", comment: "Failure reason when a private message exceeds the wire size limit")
        notifyUI { [weak self] in
            self?.deliverTransportEvent(.messageDeliveryStatusUpdated(
                messageID: messageID,
                status: .failed(reason: reason)
            ))
        }
    }

    private func sendPrivateMessage(_ content: String, to recipientID: PeerID, messageID: String) {
        // Hop like sendMessage: the Transport-facing wrappers call this from
        // the main actor (router sends, favorite notifications), and the send
        // path sync-waits on bleQueue for link state.
        if DispatchQueue.getSpecific(key: messageQueueKey) == nil {
            messageQueue.async { [weak self] in
                self?.sendPrivateMessage(content, to: recipientID, messageID: messageID)
            }
            return
        }
        // Sessions and wire recipient IDs are keyed by the short 16-hex form;
        // callers may pass the full 64-hex noise key (mirrors sendFilePrivate).
        let recipientID = recipientID.toShort()
        SecureLogger.debug("📨 Sending PM to \(recipientID.id.prefix(8))… id=\(messageID.prefix(8))… chars=\(content.count) bytes=\(content.utf8.count)", category: .ble)

        guard PrivateMessagePacket.contentFitsOnWire(content) else {
            SecureLogger.error("Private message is \(content.utf8.count) UTF-8 bytes; the wire limit is \(PrivateMessagePacket.maxContentUTF8Bytes)", category: .ble)
            reportPrivateMessageEncodingFailure(content: content, messageID: messageID)
            return
        }

        // Check if we have an established Noise session
        if noiseService.hasEstablishedSession(with: recipientID) {
            // Encrypt and send
            do {
                guard let messagePayload = BLENoisePayloadFactory.privateMessage(content: content, messageID: messageID) else {
                    SecureLogger.error("Failed to encode private message with TLV")
                    reportPrivateMessageEncodingFailure(content: content, messageID: messageID)
                    return
                }
                
                broadcastPacket(try makeEncryptedNoisePacket(messagePayload, to: recipientID))
                
                // Notify delegate that message was sent
                notifyUI { [weak self] in
                    self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: messageID, status: .sent))
                }
            } catch {
                SecureLogger.error("Failed to encrypt message: \(error)")
            }
        } else {
            // Queue message for sending after handshake completes
            SecureLogger.debug("🤝 No session with \(recipientID.id.prefix(8))…, initiating handshake and queueing message", category: .ble)
            
            // Queue the message (especially important for favorite notifications)
            onEngine {
                pendingNoiseSessionQueues.appendPrivateMessage(content: content, messageID: messageID, for: recipientID)
            }
            
            initiateNoiseHandshake(with: recipientID)
            
            // Notify delegate that message is pending
            notifyUI { [weak self] in
                self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: messageID, status: .sending))
            }
        }
    }
    
    func initiateNoiseHandshake(with peerID: PeerID) {
        let service = noiseService
        do {
            guard let initiation = try service.initiateHandshakeIfNeeded(
                with: peerID,
                retryOnTimeout: true
            ) else {
                return
            }
            messageQueue.async { [weak self, weak service] in
                guard let self,
                      let service,
                      self.noiseService === service,
                      let handshakeData = service.claimHandshakeInitiation(
                        initiation,
                        for: peerID
                      ) else {
                    return
                }
                self.broadcastNoiseHandshake(handshakeData, to: peerID)
            }
        } catch {
            SecureLogger.error("Failed to initiate handshake: \(error)")
        }
    }

    func broadcastNoiseHandshake(_ handshakeData: Data, to peerID: PeerID) {
        let packet = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: myPeerIDData,
            recipientID: Data(hexString: peerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: handshakeData,
            signature: nil,
            ttl: messageTTL
        )
        broadcastPacket(packet)
    }

    /// Starts a wire-compatible ordinary XX reconnect. The manager prepares
    /// the initiator before atomically retiring the cached transport; the
    /// one-shot claim prevents a crossed inbound message from making a stale
    /// message 1 leave after this peer has already become responder.
    func initiateNoiseReconnectHandshake(with peerID: PeerID) {
        let service = noiseService
        do {
            let initiation = try service.initiateReconnectHandshake(
                with: peerID,
                retryOnTimeout: true
            )
            messageQueue.async { [weak self, weak service] in
                guard let self,
                      let service,
                      self.noiseService === service else {
                    return
                }
                self.noteNoiseSessionCleared(for: peerID)
                guard let handshakeData = service.claimHandshakeInitiation(
                          initiation,
                          for: peerID
                      ) else {
                    return
                }
                self.broadcastNoiseHandshake(handshakeData, to: peerID)
            }
        } catch NoiseSessionError.notEstablished {
            initiateNoiseHandshake(with: peerID)
        } catch {
            SecureLogger.error(
                "Failed to initiate ordinary reconnect: \(error)",
                category: .ble
            )
        }
    }
    
    func sendPendingMessagesAfterHandshake(for peerID: PeerID) {
        // Atomically take all pending messages to process (prevents concurrent modification)
        let pendingMessages = onEngine { () -> [BLEPendingPrivateMessage] in
            pendingNoiseSessionQueues.takePrivateMessages(for: peerID)
        }

        guard !pendingMessages.isEmpty else { return }

        SecureLogger.debug("📤 Sending \(pendingMessages.count) pending messages after handshake to \(peerID.id.prefix(8))…", category: .ble)

        // Track failed messages for re-queuing
        var failedMessages: [BLEPendingPrivateMessage] = []

        // Send each pending message directly (we know session is established)
        for message in pendingMessages {
            do {
                // Use the same TLV format as normal sends to keep receiver decoding consistent
                guard let messagePayload = BLENoisePayloadFactory.privateMessage(content: message.content, messageID: message.messageID) else {
                    SecureLogger.error("Failed to encode pending private message TLV")
                    reportPrivateMessageEncodingFailure(content: message.content, messageID: message.messageID)
                    continue
                }

                // We're already on messageQueue from the callback
                broadcastPacket(try makeEncryptedNoisePacket(messagePayload, to: peerID))

                // Notify delegate that message was sent
                notifyUI { [weak self] in
                    self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: message.messageID, status: .sent))
                }

                SecureLogger.debug("✅ Sent pending message id=\(message.messageID.prefix(8))… to \(peerID.id.prefix(8))… after handshake", category: .ble)
            } catch {
                SecureLogger.error("Failed to send pending message after handshake: \(error)")
                failedMessages.append(message)

                // Notify delegate of failure
                notifyUI { [weak self] in
                    self?.deliverTransportEvent(.messageDeliveryStatusUpdated(messageID: message.messageID, status: .failed(reason: String(localized: "content.delivery.reason.encryption_failed", comment: "Failure reason shown when a message could not be encrypted for the peer"))))
                }
            }
        }

        // Re-queue any failed messages for retry on next handshake
        if !failedMessages.isEmpty {
            messageQueue.async { [weak self] in
                guard let self = self else { return }
                // Prepend failed messages to maintain order
                self.pendingNoiseSessionQueues.prependPrivateMessages(failedMessages, for: peerID)
                SecureLogger.warning("⚠️ Re-queued \(failedMessages.count) failed messages for \(peerID.id.prefix(8))…", category: .ble)
            }
        }
    }
    
    // MARK: Link-event port (bleQueue → engine)

    /// The single upward entry of the link-layer port: the bleQueue side
    /// (CoreBluetooth delegates, radio policy) and the simulated mesh
    /// report everything through here. Frames capture the panic lifecycle
    /// at the handoff; lifecycle events ride plain engine slots (the
    /// panic path clears their state wholesale either way).
    func emitLinkEvent(_ event: BLELinkEvent) {
        if case let .frameDecoded(packet, link, linkDescription) = event {
            ingestDecodedPacket(packet, link: link, linkDescription: linkDescription)
            return
        }
        messageQueue.async { [weak self] in
            self?.handleLinkEvent(event)
        }
    }

    /// Engine-confined consumer of the link-layer port: identity
    /// retirement, survivor repair, and peer-disconnect bookkeeping for
    /// every physical lifecycle transition the link layer reports.
    private func handleLinkEvent(_ event: BLELinkEvent) {
        switch event {
        case .frameDecoded:
            // Routed through ingestDecodedPacket by emitLinkEvent; frames
            // never reach the lifecycle switch.
            assertionFailure("frameDecoded must enter via emitLinkEvent")

        case let .peripheralLinkEnded(peripheralID, runPeerBookkeeping):
            let peerID = retirePeripheralLinkIdentity(peripheralID)
            guard runPeerBookkeeping else { return }
            // Peer-disconnect bookkeeping only runs once the peer's last live
            // link is gone; retirement above already repaired the reverse map.
            let peerStillLinked = peerID.map { directLinkState(for: $0).isConnected } ?? false
            if let peerID {
                SecureLogger.info(
                    "📱 Link retired link=p:\(peripheralID.prefix(8))… peer=\(peerID.id.prefix(8))… remainingLink=\(peerStillLinked)",
                    category: .ble
                )
            }
            let disconnectedPeerID = peerStillLinked ? nil : peerID
            if let disconnectedPeerID {
                peerRegistry.mutate { $0.markDisconnected(disconnectedPeerID) }
                refreshLocalTopology()
            }
            publishPeerDisconnectToUI(disconnectedPeerID)

        case let .centralLinkEnded(centralUUID):
            linkAuth.retireLink(.central(centralUUID))
            guard let peerID = linkBindings.centralRemoved(centralUUID) else { return }
            // Only the peer's last link disconnecting counts.
            let hasRemainingLink = !linkBindings.links(to: peerID).isEmpty
            SecureLogger.info(
                "📱 Link retired link=c:\(centralUUID.prefix(8))… peer=\(peerID.id.prefix(8))… remainingLink=\(hasRemainingLink)",
                category: .ble
            )
            guard !hasRemainingLink else { return }
            peerRegistry.mutate { $0.markDisconnected(peerID) }
            refreshLocalTopology()
            publishPeerDisconnectToUI(peerID)

        case let .allPeripheralLinksEnded(peripheralIDs, retireProofsAndNotify):
            handleAllLinksEnded(
                retireProofsAndNotify: retireProofsAndNotify,
                retireLinks: { peripheralIDs.forEach { linkAuth.retireLink(.peripheral($0)) } },
                clearBindings: { linkBindings.clearPeripherals() }
            )

        case let .allCentralLinksEnded(centralUUIDs, retireProofsAndNotify):
            handleAllLinksEnded(
                retireProofsAndNotify: retireProofsAndNotify,
                retireLinks: { centralUUIDs.forEach { linkAuth.retireLink(.central($0)) } },
                clearBindings: { linkBindings.clearCentrals() }
            )
        }
    }

    private func publishPeerDisconnectToUI(_ disconnectedPeerID: PeerID?) {
        notifyUI { [weak self] in
            guard let self else { return }
            let currentPeerIDs = self.peerRegistry.peerIDs
            if let disconnectedPeerID {
                self.notifyPeerDisconnectedDebounced(disconnectedPeerID)
            }
            self.requestPeerDataPublish()
            self.deliverTransportEvent(.peerListUpdated(currentPeerIDs))
        }
    }

    private func handleAllLinksEnded(
        retireProofsAndNotify: Bool,
        retireLinks: () -> Void,
        clearBindings: () -> [PeerID]
    ) {
        guard retireProofsAndNotify else {
            _ = clearBindings()
            return
        }
        retireLinks()
        let peerIDs = clearBindings()
        for peerID in peerIDs {
            notifyUI { [weak self] in
                self?.notifyPeerDisconnectedDebounced(peerID)
            }
        }
    }

    // MARK: Packet Reception

    /// The bleQueue → engine handoff for every frame the link layer
    /// decodes: the radio side hands up (packet, linkID) and all
    /// attribution — binding lookup, spoof rejection, raw-announce
    /// binding, ingress recording — happens on the engine, the queue that
    /// owns the identity domain. Captures the panic lifecycle at the
    /// handoff, like `handleReceivedPacket`.
    ///
    /// Per-link frame order is preserved end to end (bleQueue and the
    /// engine are both serial), so an announce that binds a link is
    /// attributed before the directed frames that ride behind it — the
    /// same-batch spoof protection the old bleQueue-side attribution
    /// enforced with a batch-local binding.
    private func ingestDecodedPacket(
        _ packet: BitchatPacket,
        link: BLEIngressLinkID,
        linkDescription: String
    ) {
        guard let lifecycleGeneration = capturePanicLifecycleGeneration() else { return }
        messageQueue.async { [weak self] in
            guard let self,
                  self.isCurrentPanicLifecycleGeneration(lifecycleGeneration) else {
                return
            }
            self.attributeAndHandlePacket(packet, link: link, linkDescription: linkDescription)
        }
    }

    /// Engine-confined attribution: resolves the link's bound owner,
    /// admits or rejects the claimed sender, lets a direct raw announce
    /// bind an unbound link (rotation rebinds still require a verified
    /// announce — `rebindLinkAfterVerifiedDirectAnnounce`), records
    /// ingress, and hands the packet to the handler pipeline.
    private func attributeAndHandlePacket(
        _ packet: BitchatPacket,
        link: BLEIngressLinkID,
        linkDescription: String
    ) {
        let claimedSenderID = PeerID(hexData: packet.senderID)
        let context = acceptedIngressContext(
            for: packet,
            claimedSenderID: claimedSenderID,
            boundPeerID: linkBindings.boundPeer(for: link),
            linkDescription: linkDescription
        )
        guard let context else { return }

        if packet.type != MessageType.announce.rawValue {
            SecureLogger.debug("📦 Decoded packet type: \(packet.type) from sender: \(claimedSenderID.id.prefix(8))… (\(linkDescription))", category: .ble)
        }

        let messageID = BLEIngressLinkRegistry.messageID(for: packet)
        let priorIngressPeers = ingressLinks.allPeerIDs(forMessageID: messageID)
        guard recordIngressIfNew(messageID: messageID, link: link, peerID: context.receivedFromPeerID) else {
            // A duplicate copy of an already signature-verified direct announce
            // arriving on a second unbound link (e.g. dual links to one phone)
            // may bind that unbound link safely; unverified announces never
            // enter `verifiedDirectAnnounceOwners` and never bind any link.
            if packet.type == MessageType.announce.rawValue,
               packet.ttl == messageTTL,
               linkBindings.boundPeer(for: link) == nil,
               verifiedDirectAnnounceOwners.value(for: messageID, now: Date()) == claimedSenderID {
                bindUnboundLinkAfterVerifiedDirectAnnounce(link, to: claimedSenderID)
            }
            // Broadcast duplicate suppression: if a distinct neighbor already
            // relayed this broadcast while our own relay is waiting in its
            // jitter window, cancel our scheduled relay in dense graphs.
            // Fragments, live voice frames (not gossip-synced), and directed
            // packets are excluded.
            if packet.type != MessageType.fragment.rawValue,
               packet.type != MessageType.voiceFrame.rawValue,
               BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID),
               !priorIngressPeers.contains(context.receivedFromPeerID),
               BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: peerRegistry.connectedCount) {
                scheduledRelays.cancel(messageID: messageID)
            }
            return
        }

        handleReceivedPacket(packet, from: context.receivedFromPeerID, precomputedMessageID: messageID)
    }

    func handleReceivedPacket(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        precomputedMessageID: String? = nil
    ) {
        let isNoisePacket = packet.type == MessageType.noiseHandshake.rawValue
            || packet.type == MessageType.noiseEncrypted.rawValue

        // Capture the panic lifecycle at the first off-messageQueue handoff.
        if DispatchQueue.getSpecific(key: messageQueueKey) == nil {
            guard let lifecycleGeneration =
                    capturePanicLifecycleGeneration() else {
                return
            }
            #if DEBUG
            _test_beforeReceivePacketHandoff?()
            #endif
            messageQueue.async { [weak self] in
                guard let self,
                      self.isCurrentPanicLifecycleGeneration(
                          lifecycleGeneration
                      ) else {
                    return
                }
                #if DEBUG
                self._test_onReceivePacketHandoff?()
                #endif
                self.handleReceivedPacketOnQueue(packet, from: peerID, precomputedMessageID: precomputedMessageID)
            }
            return
        }

        if isNoisePacket {
            guard let lifecycleGeneration =
                    capturePanicLifecycleGeneration() else {
                return
            }
            messageQueue.async { [weak self] in
                guard let self,
                      self.isCurrentPanicLifecycleGeneration(
                          lifecycleGeneration
                      ) else {
                    return
                }
                self.handleReceivedPacketOnQueue(packet, from: peerID, precomputedMessageID: precomputedMessageID)
            }
        } else {
            handleReceivedPacketOnQueue(packet, from: peerID, precomputedMessageID: precomputedMessageID)
        }
    }

    private func handleReceivedPacketOnQueue(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        precomputedMessageID: String? = nil
    ) {
        let context = BLEReceivePipeline.context(
            for: packet,
            localPeerID: myPeerID,
            precomputedMessageID: precomputedMessageID
        )
        let senderID = context.senderID
        let messageID = context.messageID
        
        // Only log non-announce packets to reduce noise
        if context.logsHandlingDetails {
            // Log packet details for debugging
            SecureLogger.debug(
                "📦 Rx pkt=\(messageID.prefix(16))… type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) ttl=\(packet.ttl) via=\(peerID.id.prefix(8))…",
                category: .ble
            )
        }
        
        if dropDuplicatePacketIfNeeded(
            context: context,
            messageID: messageID,
            isBroadcast: BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
        ) { return }
        
        // Update peer info without verbose logging - update the peer we received from, not the original sender
        updatePeerLastSeen(peerID)

        // Already executing on the serial engine queue; record traffic and route health inline.
        recentTrafficTracker.recordPacket(at: Date())
        sourceRouteFailures.noteInboundActivity(from: senderID)

        // Per-peer protocol version: originated source routes only use hops
        // observed speaking v2 (a v1-only node cannot decode v2 frames).
        if packet.version >= 2 {
            meshTopology.recordObservedVersion(packet.version, for: packet.senderID)
            if peerID != senderID {
                meshTopology.recordObservedVersion(packet.version, for: routingData(for: peerID))
            }
        }

        #if os(iOS)
        // The maintenance timer is suspended with the app, so a packet arriving
        // while backgrounded means the radio woke us — use the wake window to
        // run the announce/flush/drain pass the timer would have run.
        if !isAppActive {
            bleQueue.async { [weak self] in self?.performBackgroundWakeMaintenanceIfStale() }
        }
        #endif


        // Process by type
        switch context.messageType {
        case .announce:
            guard handleAnnounce(packet, from: senderID) else { return }

        case .announceV2:
            // Parsed and ignored on purpose. The wire format and derivations are
            // implemented and tested (see PeerIDRotation, AnnounceV2Packet), but
            // consuming presence from it needs the replacement identity binding
            // and the peer-list policy for unverified presence, both of which are
            // still open questions in docs/PEER-ID-ROTATION.md. Accepting it now
            // would add unauthenticated entries to the peer list.
            break

        case .message:
            guard handleMessage(packet, from: senderID) else { return }
            
        case .requestSync:
            handleRequestSync(packet, from: senderID)
            
        case .noiseHandshake:
            handleNoiseHandshake(packet, from: senderID)
            
        case .noiseEncrypted:
            handleNoiseEncrypted(packet, from: senderID)
            
        case .fragment:
            guard handleFragment(packet, from: senderID, receivedFrom: peerID) else { return }
            
        case .fileTransfer:
            // Broadcast files that fail sender authentication must not spread
            // to downstream (possibly older, ungated) nodes; skip the relay
            // step below, like invalid board posts and voice frames.
            guard handleFileTransfer(packet, from: senderID) else { return }

        case .courierEnvelope:
            handleCourierEnvelope(packet, from: peerID)

        case .groupMessage:
            guard handleGroupMessage(packet, from: senderID) else { return }

        case .prekeyBundle:
            guard handlePrekeyBundle(packet, from: senderID) else { return }

        case .boardPost:
            // Invalid or deleted posts must not spread; skip the relay step.
            guard handleBoardPost(packet, from: senderID) else { return }
        case .nostrCarrier:
            handleNostrCarrier(packet, from: peerID)

        case .voiceFrame:
            // Rejected frames (unsigned/stale/spoofed) must not spread; skip
            // the relay step below, like invalid board posts.
            guard handleVoiceFrame(packet, from: senderID) else { return }

        case .ping:
            // Rate limiting must key on the ingress link (`peerID`), not the
            // packet-claimed sender: pings are unsigned, so `senderID` is
            // attacker-controlled and rotating it would reset the budget.
            handleMeshPing(packet, fromLink: peerID)

        case .pong:
            handleMeshPong(packet, from: senderID)

        case .leave:
            // A forged leave must neither evict the claimed peer nor spread
            // to downstream nodes.
            guard handleLeave(packet, from: senderID) else { return }

        case .none:
            // Drop unrecognized wire types instead of blindly relaying up to
            // the default 128 KiB payload limit with no authentication.
            SecureLogger.warning("⚠️ Dropping unknown message type: \(packet.type)", category: .ble)
            return
        }
        
        if forwardAlongRouteIfNeeded(packet) {
            return
        }
        
        scheduleRelayIfNeeded(packet, senderID: senderID, messageID: messageID)
    }

    private func dropDuplicatePacketIfNeeded(
        context: BLEReceivedPacketContext,
        messageID: String,
        isBroadcast: Bool
    ) -> Bool {
        guard context.shouldDeduplicate, messageDeduplicator.isDuplicate(messageID) else {
            return false
        }

        if context.logsHandlingDetails {
            SecureLogger.debug("⚠️ Duplicate packet ignored: \(messageID.prefix(24))…", category: .ble)
        }

        let connectedCount = peerRegistry.connectedCount
        if isBroadcast,
           BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: connectedCount) {
            if scheduledRelays.cancel(messageID: messageID), context.logsHandlingDetails {
                SecureLogger.debug(
                    "🔁 Relay cancelled (dup suppress) pkt=\(messageID.prefix(16))… deg=\(connectedCount)",
                    category: .ble
                )
            }
        }

        return true
    }

    private func scheduleRelayIfNeeded(_ packet: BitchatPacket, senderID: PeerID, messageID: String) {
        let degree = peerRegistry.connectedCount
        let decision = BLEReceivePipeline.relayDecision(
            for: packet,
            senderID: senderID,
            localPeerID: myPeerID,
            degree: degree,
            highDegreeThreshold: highDegreeThreshold
        )
        let isAnnounce = packet.type == MessageType.announce.rawValue
        guard decision.shouldRelay else {
            if !isAnnounce,
               senderID != myPeerID,
               !( !BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
                    && PeerID(hexData: packet.recipientID) == myPeerID ) {
                SecureLogger.debug(
                    "🔁 Relay drop pkt=\(messageID.prefix(16))… type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) ttl=\(packet.ttl) deg=\(degree)",
                    category: .ble
                )
            }
            return
        }

        if !isAnnounce {
            SecureLogger.debug(
                "🔁 Relay scheduled pkt=\(messageID.prefix(16))… type=\(Self.packetTypeLabel(packet.type)) src=\(senderID.id.prefix(8))… dst=\(Self.recipientLabel(packet.recipientID)) ttl=\(packet.ttl)->\(decision.newTTL) delay=\(decision.delayMs)ms deg=\(degree)",
                category: .ble
            )
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            _ = self.onEngine {
                self.scheduledRelays.remove(messageID: messageID)
            }
            var relayPacket = packet
            relayPacket.ttl = decision.newTTL
            self.broadcastPacket(relayPacket, precomputedMessageID: messageID)
        }

        scheduledRelays.schedule(work, messageID: messageID)
        engineScheduler.schedule(after: Double(decision.delayMs) / 1_000, execute: work)
    }

    static func packetTypeLabel(_ rawType: UInt8) -> String {
        let name = MessageType(rawValue: rawType)?.description ?? "unknown"
        return "\(name)(0x\(String(format: "%02x", rawType)))"
    }

    static func recipientLabel(_ recipientID: Data?) -> String {
        guard let recipientID,
              !BLEPacketFreshnessPolicy.isBroadcastRecipient(recipientID) else {
            return "bcast"
        }
        let peer = PeerID(hexData: recipientID)
        return "\(peer.id.prefix(8))…"
    }

    private func logStartupIdentityBanner() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let fp = noiseService.getIdentityFingerprint()
        SecureLogger.info(
            "🚀 Session start peer=\(myPeerID.id.prefix(8))… fp=\(fp.prefix(8))… app=\(version)(\(build)) logLevel=\(SecureLogger.minimumLevel.rawValue)",
            category: .ble
        )
    }
    
    // MARK: Helper Functions
    
    func sendPendingNoisePayloadsAfterHandshake(for peerID: PeerID) {
        let payloads = onEngine { () -> [BLEPendingTypedPayload] in
            pendingNoiseSessionQueues.takeTypedPayloads(for: peerID)
        }
        guard !payloads.isEmpty else { return }
        SecureLogger.debug("📤 Sending \(payloads.count) pending noise payloads to \(peerID.id.prefix(8))… after handshake", category: .ble)
        for pending in payloads {
            let isPrivateMedia = NoisePayloadType.isPrivateFile(rawValue: pending.payload.first)
            let privateMediaTransferId = isPrivateMedia ? pending.transferId : nil

            if isPrivateMedia {
                switch privateMediaSendPolicy(to: peerID) {
                case .encrypted:
                    break

                case .awaitingCapabilityProof:
                    // Handshake completion alone is insufficient. Put the
                    // exact payload back until authenticated 0x21 state
                    // arrives; that handler calls this drain again.
                    onEngine {
                        enqueuePendingTypedPayload(
                            pending.payload,
                            transferId: pending.transferId,
                            for: peerID
                        )
                    }
                    continue

                case .legacyRequiresConsent, .blockedDowngrade:
                    if let transferId = pending.transferId {
                        TransferProgressManager.shared.rejectBeforeStart(
                            id: transferId,
                            reason: String(
                                localized: "content.delivery.reason.private_media_capability_unresolved",
                                defaultValue: "Could not confirm encrypted media support",
                                comment: "Failure reason when queued private media cannot be authenticated after handshake"
                            )
                        )
                        privateMediaTransferAdmissions.finish(transferId)
                    }
                    continue
                }
            }
            if let transferId = privateMediaTransferId,
               !privateMediaTransferAdmissions.isActive(transferId) {
                privateMediaTransferAdmissions.finish(transferId)
                continue
            }
            do {
                let packet = try makeEncryptedNoisePacket(pending.payload, to: peerID)
                if let transferId = privateMediaTransferId,
                   !privateMediaTransferAdmissions.isActive(transferId) {
                    privateMediaTransferAdmissions.finish(transferId)
                    continue
                }
                broadcastPacket(
                    packet,
                    transferId: pending.transferId,
                    requiresPrivateMediaAdmission: privateMediaTransferId != nil
                )
            } catch {
                SecureLogger.error("❌ Failed to send pending noise payload to \(peerID.id.prefix(8))…: \(error)")
                if let transferId = pending.transferId {
                    TransferProgressManager.shared.rejectBeforeStart(
                        id: transferId,
                        reason: String(
                            localized: "content.delivery.reason.encryption_failed",
                            defaultValue: "Failed to encrypt media",
                            comment: "Failure reason shown when queued private media cannot be encrypted after handshake"
                        )
                    )
                    privateMediaTransferAdmissions.finish(transferId)
                }
            }
        }
    }
    
    func updatePeerLastSeen(_ peerID: PeerID) {
        peerRegistry.mutate { $0.updateLastSeen(peerID, at: Date()) }
    }

    // Debounced disconnect notifier to avoid duplicate disconnect callbacks within a short window
    @MainActor
    private func notifyPeerDisconnectedDebounced(_ peerID: PeerID) {
        if disconnectNotifyDebouncer.shouldEmit(
            peerID: peerID,
            now: Date(),
            minimumInterval: TransportConfig.bleDisconnectNotifyDebounceSeconds
        ) {
            deliverTransportEvent(.peerDisconnected(peerID))
        }
    }
    
    // NEW: Publish peer snapshots to subscribers and notify Transport delegates
    func publishFullPeerData() {
        let transportPeers = peerRegistry.transportSnapshots(selfNickname: myNickname)
        notifyUI { [weak self] in
            self?.peerEventsDelegate?.didUpdatePeerSnapshots(transportPeers)
        }
    }
    
}
