import BitLogger
import BitFoundation
import Foundation
@preconcurrency import CoreBluetooth
import Combine
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// BLEService — Bluetooth Mesh Transport
/// - Emits typed `TransportEvent`s to `eventDelegate` for UI.
/// - ChatViewModel consumes them in `didReceiveTransportEvent(_:)`.
final class BLEService: NSObject, @unchecked Sendable {
    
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
    /// Engine-owned.
    var carrierRelayGate = BLECarrierRelayGate()
    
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
    private var _courierStore: CourierStore = .shared
    var courierStore: CourierStore {
        get { serviceRefsLock.withLock { _courierStore } }
        set { setServiceRef(\._courierStore, to: newValue) }
    }
    // Bulletin-board posts this device carries; injectable for tests.
    private var _boardStore: BoardStore = .shared
    var boardStore: BoardStore {
        get { serviceRefsLock.withLock { _boardStore } }
        set { setServiceRef(\._boardStore, to: newValue) }
    }
    private var _courierDepositPolicy: @MainActor @Sendable (Data, Bool) -> CourierDepositTier? = { depositorNoiseKey, isVerifiedPeer in
        if FavoritesPersistenceService.shared.isMutualFavorite(depositorNoiseKey) { return .favorite }
        return isVerifiedPeer ? .verified : nil
    }
    var courierDepositPolicy: @MainActor @Sendable (Data, Bool) -> CourierDepositTier? {
        get { serviceRefsLock.withLock { _courierDepositPolicy } }
        set { setServiceRef(\._courierDepositPolicy, to: newValue) }
    }

    // Verified one-time prekey bundles gossiped by other peers, used to seal
    // courier mail forward-secretly. Injectable for tests.
    private var _prekeyBundleStore: PrekeyBundleStore = .shared
    var prekeyBundleStore: PrekeyBundleStore {
        get { serviceRefsLock.withLock { _prekeyBundleStore } }
        set { setServiceRef(\._prekeyBundleStore, to: newValue) }
    }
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
    private var _onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)?
    var onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)? {
        get { serviceRefsLock.withLock { _onNostrCarrierPacket } }
        set { setServiceRef(\._onNostrCarrierPacket, to: newValue) }
    }
    /// Tri-Band Radio bridge hook: called on the main actor when an eligible
    /// local or relayed packet leaves the mesh so an attached LoRa radio can
    /// relay it long-range.
    var onOutboundMeshPacketForBridge: (@MainActor @Sendable (_ packet: BitchatPacket) -> Void)?
    /// Fired (off-main) when a signature-verified announce is processed —
    /// the bridge courier watch refreshes its tag set on new arrivals.
    private var _onVerifiedPeerAnnounce: ((_ peerID: PeerID) -> Void)?
    var onVerifiedPeerAnnounce: ((_ peerID: PeerID) -> Void)? {
        get { serviceRefsLock.withLock { _onVerifiedPeerAnnounce } }
        set { setServiceRef(\._onVerifiedPeerAnnounce, to: newValue) }
    }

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
    /// Physical ingress link delivering the packet currently executing on `messageQueue`,
    /// preserving physical-link attribution across synchronous fragment reassembly reinjection.
    var activePacketIngressLink: BLEIngressLinkID?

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
    private func setServiceRef<T>(
        _ keyPath: ReferenceWritableKeyPath<BLEService, T>,
        to newValue: T
    ) {
        let previous = serviceRefsLock.withLock {
            let old = self[keyPath: keyPath]
            self[keyPath: keyPath] = newValue
            return old
        }
        withExtendedLifetime(previous) {}
    }
    var _noiseService: NoiseEncryptionService
    var noiseService: NoiseEncryptionService {
        get { serviceRefsLock.withLock { _noiseService } }
        set { serviceRefsLock.withLock { _noiseService = newValue } }
    }
    /// Injected so tests can make handshake timers unlosable and drive expiry
    /// deterministically; production always passes the security-constant defaults.
    let noiseHandshakeTimeout: TimeInterval
    let noiseResponderHandshakeTimeout: TimeInterval
    let identityManager: SecureIdentityStateManagerProtocol
    let keychain: KeychainManagerProtocol
    let idBridge: NostrIdentityBridge
    let localIdentityState = BLELocalIdentityStateStore()
    /// Engine-confined latch set when `reloadIdentityFromKeychain()` is deferred
    /// by a transient Keychain error so protected-data unlock or app activation
    /// retries the reload once Keychain access recovers.
    private var pendingIdentityReload = false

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
    // Bounded GATT service-discovery retry attempts per peripheral UUID (bleQueue-owned)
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
    // Bounded iOS background task assertion keeping multi-hop background BLE
    // handshakes and local notifications alive until completion.
    let backgroundWakeCoordinator = BLEBackgroundWakeCoordinator()
    // Debounce duplicate disconnect notifies
    var disconnectNotifyDebouncer = BLEPeerEventDebouncer()
    // Track recently verified direct announce messageIDs → owner peerID so a
    // second unbound link carrying the identical verified announce (duplicate
    // links to one phone) can still bind safely after dedup without ever
    // binding on unverified announces. Engine-confined.
    var verifiedDirectAnnounceOwners = BoundedCache<String, PeerID>(capacity: 256, ttl: 60)
    // Track the latest Noise handshake packet messageID that established a
    // fresh authenticated session per peer so a direct copy arriving right
    // after a faster relayed copy in a multi-link mesh still marks the peer's
    // bound direct link authenticated. Engine-confined.
    var authenticatedHandshakePacketOwners = BoundedCache<PeerID, String>(capacity: 128, ttl: 60)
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
    private var pendingPeerListEventPublish = false
    func requestPeerDataPublish(includePeerListEvent: Bool = false) {
        peerPublishCoalescerLock.lock()
        if includePeerListEvent {
            pendingPeerListEventPublish = true
        }
        let action = peerPublishCoalescer.requestPublish(now: Date())
        let emitPeerListNow: Bool
        if case .publishNow = action {
            emitPeerListNow = pendingPeerListEventPublish
            pendingPeerListEventPublish = false
        } else {
            emitPeerListNow = false
        }
        peerPublishCoalescerLock.unlock()

        switch action {
        case .publishNow:
            publishFullPeerData(includePeerListEvent: emitPeerListNow)
        case .schedule(let delay):
            engineScheduler.schedule(after: delay) { [weak self] in
                guard let self = self else { return }
                self.peerPublishCoalescerLock.lock()
                self.peerPublishCoalescer.scheduledPublishFired(now: Date())
                let emitPeerList = self.pendingPeerListEventPublish
                self.pendingPeerListEventPublish = false
                self.peerPublishCoalescerLock.unlock()
                self.publishFullPeerData(includePeerListEvent: emitPeerList)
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
        noiseHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryHandshakeTimeout,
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
        self.noiseHandshakeTimeout = noiseHandshakeTimeout
        self.noiseResponderHandshakeTimeout = noiseResponderHandshakeTimeout
        self._noiseService = NoiseEncryptionService(
            keychain: keychain,
            ordinaryHandshakeTimeout: noiseHandshakeTimeout,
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
            MainActor.assumeIsolated {
                isAppActive = UIApplication.shared.applicationState == .active
                #if DEBUG
                refreshCachedBackgroundTimeRemaining()
                #endif
            }
        } else {
            // queue-contract-ok: init-time only — no engine or bleQueue work
            // exists yet that main could be sync-waiting on, so this cannot
            // pair into a cycle. Everything after init caches main-actor
            // state instead (see scheduleBluetoothStatusSample).
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    isAppActive = UIApplication.shared.applicationState == .active
                    #if DEBUG
                    refreshCachedBackgroundTimeRemaining()
                    #endif
                }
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
        #elseif os(macOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        #endif

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleProtectedDataDidBecomeAvailable),
            name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
            object: nil
        )
        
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
                properties: BLEService.peripheralCharacteristicProperties,
                value: nil,
                permissions: BLEService.peripheralCharacteristicPermissions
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
        NotificationCenter.default.removeObserver(self)
    }

    /// Close radio admission before application state starts disappearing.
    /// CoreBluetooth callbacks consult the same gate and cannot restart scan
    /// or advertising while the full panic transaction is incomplete.
    func suspendForPanicReset() {
        setPanicSuspended(true)
        backgroundWakeCoordinator.endWakeWindow()
        noisePacketHandler.resetForPanic()
        gossipSyncManager?.stopAndWipeSynchronously()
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
            pendingIdentityReload = false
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

    var hasEphemeralStaticIdentityKey: Bool {
        onEngine { noiseService.usesEphemeralStaticIdentityKey }
    }

    var hasEphemeralSigningKey: Bool {
        onEngine { noiseService.usesEphemeralSigningKey }
    }

    /// Whether Keychain holds a different persisted identity than the active
    /// durable BLE identity. A locked-boot ephemeral key is not a persona
    /// change, and an unreadable Keychain fails closed to `false`.
    func hasPendingKeychainIdentityChange() -> Bool {
        onEngine { noiseService.hasPendingPersistedIdentityKeyChange() }
    }

    func wipePrekeyBundles(unlessStoredIn store: PrekeyBundleStore) {
        let ownStore = prekeyBundleStore
        if ownStore !== store {
            ownStore.wipe()
        }
    }

    /// Atomically reloads `NoiseEncryptionService` from Keychain after an
    /// identity restore or Mac ↔ iPhone device link (preserving the newly
    /// imported Curve25519 static key and Ed25519 signing key).
    ///
    /// Short-circuits as a no-op when persisted Keychain keys match the active
    /// non-ephemeral BLE identity (preserving established Noise sessions),
    /// defers while Keychain is transiently locked, and flushes active BLE
    /// link/queue state when the cryptographic persona actually changes.
    func reloadIdentityFromKeychain() {
        reloadIdentityFromKeychain(onlyIfPending: false)
    }

    func reloadIdentityFromKeychain(onlyIfPending: Bool) {
        let reloadResult: (
            didReloadIdentity: Bool,
            didReloadPrekeys: Bool,
            transfers: [(id: String, workItems: [DispatchWorkItem])],
            pingTimeouts: [DispatchWorkItem]
        ) = onEngine {
            guard !isPanicSuspended else { return (false, false, [], []) }
            if onlyIfPending {
                guard pendingIdentityReload else { return (false, false, [], []) }
            }
            switch noiseService.evaluateKeychainIdentityReloadDisposition() {
            case .unreadable:
                pendingIdentityReload = true
                SecureLogger.warning(
                    "Keychain unavailable; deferring BLE identity reload and preserving active BLE identity",
                    category: .keychain
                )
                return (false, false, [], [])
            case .unchanged:
                pendingIdentityReload = false
                let prekeysChanged = noiseService.reloadPrekeysFromKeychain()
                if prekeysChanged {
                    lastPrekeyBundleSentAt = nil
                }
                return (false, prekeysChanged, [], [])
            case .changed, .missingInKeychain:
                break
            }

            gossipSyncManager?.stop()
            gossipSyncManager = nil

            noisePacketHandler.resetForPanic()
            pendingNoiseSessionQueues.removeAll()
            let transfers = outboundFragmentTransfers.removeAll()
            let pingTimeouts = meshPings.reset()
            peerRegistry.mutate { $0.removeAll() }
            fragmentAssemblyBuffer.removeAll()
            sourceRouteFailures = BLESourceRouteFailureCache()
            pendingDirectedRelays.removeAll()
            ingressLinks.removeAll()
            verifiedDirectAnnounceOwners.removeAll()
            authenticatedHandshakePacketOwners.removeAll()
            pendingPrekeyBundles.removeAll()
            recentTrafficTracker.removeAll()
            scheduledRelays.cancelAll()
            linkBindings.removeAll()
            linkAuth.removeAll()
            privateMediaSessions.panicReset()
            openedCourierMessageIDs = BoundedIDSet(capacity: TransportConfig.courierOpenedMessageIDCap)
            lastPrekeyBundleSentAt = nil
            reconnectLogDebouncer.removeAll()
            noiseService.clearEphemeralStateForPanic()
            let reloaded = NoiseEncryptionService(
                keychain: keychain,
                ordinaryHandshakeTimeout: noiseHandshakeTimeout,
                ordinaryResponderHandshakeTimeout: noiseResponderHandshakeTimeout
            )
            noiseService = reloaded
            configureNoiseServiceCallbacks(for: reloaded)
            refreshPeerIdentity()
            selfBroadcastTracker.removeAll()
            announceThrottle.reset()
            pendingIdentityReload = reloaded.usesEphemeralStaticIdentityKey || reloaded.usesEphemeralSigningKey
            return (true, false, transfers, pingTimeouts)
        }
        guard reloadResult.didReloadIdentity else {
            if reloadResult.didReloadPrekeys {
                if !isPanicSuspended {
                    sendPrekeyBundle(force: true)
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        BridgeCourierService.shared.refresh()
                    }
                } else {
                    Task { @MainActor in
                        BridgeCourierService.shared.refresh()
                    }
                }
            }
            return
        }

        for entry in reloadResult.transfers {
            entry.workItems.forEach { $0.cancel() }
            TransferProgressManager.shared.cancel(id: entry.id)
        }
        reloadResult.pingTimeouts.forEach { $0.cancel() }

        bleQueue.sync {
            pendingPeripheralWrites.removeAll()
            pendingNotifications.removeAll()
            pendingWriteBuffers.removeAll()
            for state in linkStateStore.peripheralStates {
                centralManager?.cancelPeripheralConnection(state.peripheral)
            }
            // Central-role peripheral connections were cancelled above, while
            // remote centrals subscribed to our still-published characteristic
            // stay physically subscribed across key rotation and must remain
            // reachable for the forced rotation announce and subsequent traffic.
            linkStateStore.resetForIdentityRotation(
                preservingSubscribedCentrals: BLEService.shouldPreserveSubscribedCentralsOnIdentityReload(
                    hasPublishedCharacteristic: characteristic != nil,
                    isPanicSuspended: isPanicSuspended
                )
            )
            radio.reset()
            subscriptionAnnounceLimiter.removeAll()
            if !isPanicSuspended {
                radio.startScanning()
            }
        }
        messageDeduplicator.reset()
        meshTopology.reset()
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                disconnectNotifyDebouncer.removeAll()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.disconnectNotifyDebouncer.removeAll()
            }
        }
        guard !isPanicSuspended else { return }
        restartGossipManager()
        requestPeerDataPublish()
        sendAnnounce(forceSend: true)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                BridgeCourierService.shared.refresh()
            }
        } else {
            Task { @MainActor in
                BridgeCourierService.shared.refresh()
            }
        }
    }

    @objc private func handleProtectedDataDidBecomeAvailable() {
        retryPendingIdentityReloadIfNeeded()
    }

    func retryPendingIdentityReloadIfNeeded() {
        reloadIdentityFromKeychain(onlyIfPending: true)
    }

    func resetIdentityForPanic(
        currentNickname: String,
        restartServices: Bool = true
    ) {
        gossipSyncManager?.stopAndWipeSynchronously()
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
            authenticatedHandshakePacketOwners.removeAll()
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
            pendingIdentityReload = false
            noiseService.clearEphemeralStateForPanic()
            noiseService.clearPersistentIdentity()

            let newNoise = NoiseEncryptionService(
                keychain: keychain,
                ordinaryHandshakeTimeout: noiseHandshakeTimeout,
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

    let externalNoiseCallbacksLock = NSLock()
    var externalPeerAuthenticatedHandlers: [(PeerID, String) -> Void] = []
    var externalHandshakeRequiredHandler: ((PeerID) -> Void)?

}
