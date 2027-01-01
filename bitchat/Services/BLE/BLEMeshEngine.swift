//
// BLEMeshEngine.swift
// bitchat
//
// Engine-queue-confined BLE mesh protocol engine. Owns all `messageQueue`
// protocol state (link authentication, link bindings, routing, announce/rebind,
// fragmentation, Noise session queues, courier/board/file handlers), consumes
// `BLELinkEvent` via `handleLinkEvent(_:) -> [BLELinkEffect]`, and issues
// downward physical commands to `BLELinkLayer`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation
import Synchronization

/// Serial mesh protocol engine owned by `BLEService`.
///
/// Concurrency contract (see `docs/BLE-ARCHITECTURE-V3.md`):
/// - All mutable protocol state here is confined to `messageQueue`.
/// - External callers enter synchronously only through `onEngine(_:)`.
/// - `BLELinkLayer` (`bleQueue`) reports upward via `BLELinkLayerDelegate` /
///   `BLELinkEvent` and never sync-waits on `messageQueue`.
/// - Downward physical commands travel as typed `BLELinkEffect` values or
///   synchronous link-layer snapshot/admission helpers.
final class BLEMeshEngine: @unchecked Sendable {

    // MARK: - Protocol Constants

    // Default per-fragment chunk size when link limits are unknown
    let defaultFragmentSize = TransportConfig.bleDefaultFragmentSize
    let bleMaxMTU = 512
    let maxMessageLength = TransportConfig.maxMessageLength
    let messageTTL: UInt8 = TransportConfig.messageTTLDefault
    // Flood/battery controls
    let maxInFlightAssemblies = TransportConfig.bleMaxInFlightAssemblies
    let highDegreeThreshold = TransportConfig.bleHighDegreeThreshold
    static let pendingPrekeyBundleCap = 64

    // MARK: - Physical Link Layer Port

    let linkLayer: BLELinkLayer

    // MARK: - Engine-Owned Identity & Routing Domain (`messageQueue`)

    // Per-link Noise authentication + rebind containment (courier handover
    // needs proof that a session was established *on this current ingress
    // link*, not merely that some session exists for the claimed ID), and the
    // identity↔link bindings that qualify every attribution decision.
    //
    // A binding can briefly outlive its physical link (the delegate's
    // retirement hop is async) — every query that needs liveness joins against
    // the physical store via `readLinkState`.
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

    /// Debug-traps any identity-domain access off the engine queue.
    func assertLinkIdentityEngineOwned() {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(messageQueue))
        #endif
    }

    /// Engine-owned.
    var carrierRelayGate = BLECarrierRelayGate()

    // Lock-backed peer registry so the main actor reads directly without
    // blocking on the engine queue.
    let peerRegistry = BLEPeerRegistryStore()

    // Efficient message deduplication
    let messageDeduplicator = MessageDeduplicator()

    // MARK: - Service Collaborator References (Lock-Backed)

    let serviceRefsLock = NSLock()
    private func setServiceRef<T>(
        _ keyPath: ReferenceWritableKeyPath<BLEMeshEngine, T>,
        to newValue: T
    ) {
        let previous = serviceRefsLock.withLock {
            let old = self[keyPath: keyPath]
            self[keyPath: keyPath] = newValue
            return old
        }
        withExtendedLifetime(previous) {}
    }

    // Courier store-and-forward
    private var _courierStore: CourierStore = .shared
    var courierStore: CourierStore {
        get { serviceRefsLock.withLock { _courierStore } }
        set { setServiceRef(\._courierStore, to: newValue) }
    }
    // Bulletin-board posts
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

    // Verified one-time prekey bundles gossiped by other peers
    private var _prekeyBundleStore: PrekeyBundleStore = .shared
    var prekeyBundleStore: PrekeyBundleStore {
        get { serviceRefsLock.withLock { _prekeyBundleStore } }
        set { setServiceRef(\._prekeyBundleStore, to: newValue) }
    }
    // Throttle for re-broadcasting our own (unchanged) bundle (engine-confined)
    var lastPrekeyBundleSentAt: Date?
    // Prekey bundles that arrived before Noise authentication (0x21) bound
    // their owner's signing key (engine-confined).
    var pendingPrekeyBundles: [PeerID: BitchatPacket] = [:]

    // Gateway & bridge callbacks
    private var _onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)?
    var onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)? {
        get { serviceRefsLock.withLock { _onNostrCarrierPacket } }
        set { setServiceRef(\._onNostrCarrierPacket, to: newValue) }
    }
    var onOutboundMeshPacketForBridge: (@MainActor @Sendable (_ packet: BitchatPacket) -> Void)?
    private var _onVerifiedPeerAnnounce: (@Sendable (_ peerID: PeerID) -> Void)?
    var onVerifiedPeerAnnounce: (@Sendable (_ peerID: PeerID) -> Void)? {
        get { serviceRefsLock.withLock { _onVerifiedPeerAnnounce } }
        set { setServiceRef(\._onVerifiedPeerAnnounce, to: newValue) }
    }

    #if DEBUG
    var _test_onOutboundPacket: (@Sendable (BitchatPacket) -> Void)?
    var _test_beforeReceivePacketHandoff: (@Sendable () -> Void)?
    var _test_onReceivePacketHandoff: (@Sendable () -> Void)?
    var _test_onPrivateMediaSessionReconciled: (@Sendable (PeerID) -> Void)?
    var _test_beforePrivateMediaDeferredSend: (@Sendable (String) -> Void)?
    var _test_beforeHandshakeRecoveryEnqueued: (@Sendable (PeerID) -> Void)?
    #endif

    // MARK: - Protocol State (`messageQueue`-Confined + Lock-Backed)

    var selfBroadcastTracker = BLESelfBroadcastTracker()
    let meshTopology = MeshTopologyTracker()
    var sourceRouteFailures = BLESourceRouteFailureCache()
    var meshPings = BLEMeshPingTracker()
    /// Physical ingress link delivering the packet currently executing on
    /// `messageQueue`, preserving physical-link attribution across synchronous
    /// fragment reassembly reinjection.
    var activePacketIngressLink: BLEIngressLinkID?

    var fragmentAssemblyBuffer = BLEFragmentAssemblyBuffer()
    var outboundFragmentTransfers = BLEOutboundFragmentTransferScheduler()
    lazy var privateMediaTransferAdmissions = BLEPrivateMediaTransferAdmissionRegistry { [weak self] transferId in
        self?.handlePrivateMediaAdmissionExpiry(transferId)
    }
    let privateMediaSessions = BLEPrivateMediaSessionStore()
    let incomingFileStore: BLEIncomingFileStore
    let announceThrottle = BLEAnnounceThrottle()

    // Platform app-activity state pushed by `BLEService` (no UIKit/AppKit here)
    #if os(iOS)
    private let appActiveLock = NSLock()
    private var _isAppActive: Bool = true
    var isAppActive: Bool {
        get { appActiveLock.withLock { _isAppActive } }
        set { appActiveLock.withLock { _isAppActive = newValue } }
    }
    var onRequestBluetoothStatusLog: ((String) -> Void)?
    #if DEBUG
    private let backgroundTimeLock = NSLock()
    private var _cachedBackgroundTimeRemaining: TimeInterval = .greatestFiniteMagnitude
    var cachedBackgroundTimeRemaining: TimeInterval {
        get { backgroundTimeLock.withLock { _cachedBackgroundTimeRemaining } }
        set { backgroundTimeLock.withLock { _cachedBackgroundTimeRemaining = newValue } }
    }
    #endif
    #endif

    // MARK: - Lifecycle Gate

    let panicLifecycleLock = NSLock()
    var _isPanicSuspended: Bool
    var panicLifecycleGeneration: UInt64 = 0

    // MARK: - Identity & Crypto

    var _noiseService: NoiseEncryptionService
    var noiseService: NoiseEncryptionService {
        get { serviceRefsLock.withLock { _noiseService } }
        set { setServiceRef(\._noiseService, to: newValue) }
    }
    let noiseHandshakeTimeout: TimeInterval
    let noiseResponderHandshakeTimeout: TimeInterval
    let identityManager: SecureIdentityStateManagerProtocol
    let keychain: KeychainManagerProtocol
    let idBridge: NostrIdentityBridge
    let localIdentityState = BLELocalIdentityStateStore()
    /// Lock-backed latch set when `reloadIdentityFromKeychain()` is deferred
    /// by a transient Keychain error so unlock/activation observers can
    /// short-circuit on the main thread without blocking on `messageQueue`.
    private let pendingIdentityReloadState = Mutex(false)
    private let pendingGossipResetState = Mutex(false)

    private var hasPendingIdentityReload: Bool {
        pendingIdentityReloadState.withLock { $0 }
    }

    private func setPendingIdentityReload(_ pending: Bool) {
        pendingIdentityReloadState.withLock { $0 = pending }
    }

    private var hasPendingGossipReset: Bool {
        pendingGossipResetState.withLock { $0 }
    }

    private func setPendingGossipReset(_ pending: Bool) {
        pendingGossipResetState.withLock { $0 = pending }
    }

    // MARK: - Serial Engine Queue & Scheduler

    /// Single serial domain owning every piece of mesh protocol state.
    let messageQueue = DispatchQueue(label: "mesh.message")
    let messageQueueKey = DispatchSpecificKey<Void>()
    /// Single source of deferred engine work (injectable for deterministic tests).
    let engineScheduler: BLEEngineScheduling

    /// Runs `body` exclusively with respect to all engine-owned state.
    /// Executes inline when already on `messageQueue`; otherwise blocks until
    /// ahead-of-queue work drains.
    ///
    /// Sync-edge order (deadlock freedom):
    /// `main / test threads / mesh.sync ──▶ engine ──▶ bleQueue`
    ///                                       `└──▶ noise / identity queues`
    func onEngine<T>(_ body: () -> T) -> T {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(linkLayer.bleQueue))
        #endif
        if DispatchQueue.getSpecific(key: messageQueueKey) != nil {
            return body()
        }
        // queue-contract-ok: this is the single sanctioned sync entry — the
        // trap above is exactly what BLEQueueContractTests exists to protect.
        return messageQueue.sync(execute: body)
    }

    // MARK: - Effect Collection (`handleLinkEvent(_:) -> [BLELinkEffect]`)

    /// Non-nil while `handleLinkEvent(_:)` is executing on `messageQueue` so
    /// synchronous downward commands emitted during the event turn are returned
    /// in `[BLELinkEffect]` and batch-applied by the caller.
    private var pendingEffectBatch: [BLELinkEffect]?

    func emitEffect(_ effect: BLELinkEffect) {
        if DispatchQueue.getSpecific(key: messageQueueKey) != nil,
           pendingEffectBatch != nil {
            pendingEffectBatch?.append(effect)
        } else {
            linkLayer.apply(effect)
        }
    }

    func withEffectCollection(_ body: () -> Void) -> [BLELinkEffect] {
        assertLinkIdentityEngineOwned()
        let previousBatch = pendingEffectBatch
        pendingEffectBatch = []
        defer { pendingEffectBatch = previousBatch }
        body()
        return pendingEffectBatch ?? []
    }

    // MARK: - Queues, Caches & Protocol Handlers

    var pendingNoiseSessionQueues = BLENoiseSessionQueues()
    var scheduledRelays = BLEScheduledRelayStore()
    let recentTrafficTracker: BLERecentTrafficMonitor
    var ingressLinks = BLEIngressLinkRegistry()
    var openedCourierMessageIDs = BoundedIDSet(capacity: TransportConfig.courierOpenedMessageIDCap)
    let logRateLimiter: BLELogRateLimiter
    var disconnectNotifyDebouncer = BLEPeerEventDebouncer()
    var verifiedDirectAnnounceOwners = BoundedCache<String, PeerID>(capacity: 256, ttl: 60)
    var authenticatedHandshakePacketOwners = BoundedCache<PeerID, String>(capacity: 128, ttl: 60)
    var pendingDirectedRelays = BLEDirectedRelaySpool()
    var reconnectLogDebouncer = BLEPeerEventDebouncer()

    lazy var announceHandler = BLEAnnounceHandler(environment: makeAnnounceHandlerEnvironment())
    lazy var publicMessageHandler = BLEPublicMessageHandler(environment: makePublicMessageHandlerEnvironment())
    lazy var noisePacketHandler = BLENoisePacketHandler(environment: makeNoisePacketHandlerEnvironment())
    lazy var fragmentHandler = BLEFragmentHandler(environment: makeFragmentHandlerEnvironment())
    lazy var fileTransferHandler = BLEFileTransferHandler(environment: makeFileTransferHandlerEnvironment())

    // MARK: - Gossip Sync

    var _gossipSyncManager: GossipSyncManager?
    var gossipSyncManager: GossipSyncManager? {
        get { serviceRefsLock.withLock { _gossipSyncManager } }
        set { setServiceRef(\._gossipSyncManager, to: newValue) }
    }
    let requestSyncManager = RequestSyncManager()
    let meshBackgroundEnabled: Bool
    private let gossipArchive: GossipMessageArchive?
    private let userDefaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private var privacyModeObserver: NSObjectProtocol?
    private let lastShouldPersistHistory: Mutex<Bool>
    private let gossipArchiveAccessUnknown = Mutex<Bool>(false)
    // Serializes stopped-engine archive wipes and manager installation (stoppedArchiveLock -> serviceRefsLock).
    private let stoppedArchiveLock = NSLock()

    // MARK: - Peer Publish Coalescing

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

    // MARK: - Transport Delegates

    weak var eventDelegate: TransportEventDelegate?
    weak var peerEventsDelegate: TransportPeerEventsDelegate?

    let externalNoiseCallbacksLock = NSLock()
    var externalPeerAuthenticatedHandlers: [(PeerID, String) -> Void] = []
    var externalHandshakeRequiredHandler: ((PeerID) -> Void)?

    // MARK: - Initialization

    init(
        linkLayer: BLELinkLayer,
        recentTrafficTracker: BLERecentTrafficMonitor,
        logRateLimiter: BLELogRateLimiter,
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        meshBackgroundEnabled: Bool,
        incomingFileStore: BLEIncomingFileStore,
        startSuspendedForPanicRecovery: Bool,
        noiseHandshakeTimeout: TimeInterval,
        noiseResponderHandshakeTimeout: TimeInterval,
        engineScheduler: BLEEngineScheduling,
        gossipArchive: GossipMessageArchive? = nil,
        userDefaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        self.linkLayer = linkLayer
        self.recentTrafficTracker = recentTrafficTracker
        self.logRateLimiter = logRateLimiter
        self.engineScheduler = engineScheduler
        self.keychain = keychain
        self.idBridge = idBridge
        self.identityManager = identityManager
        self.meshBackgroundEnabled = meshBackgroundEnabled
        self.gossipArchive = gossipArchive ?? (meshBackgroundEnabled ? GossipMessageArchive() : nil)
        self.userDefaults = userDefaults
        self.notificationCenter = notificationCenter
        self.lastShouldPersistHistory = Mutex(PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults))
        self.incomingFileStore = incomingFileStore
        self._isPanicSuspended = startSuspendedForPanicRecovery
        self.noiseHandshakeTimeout = noiseHandshakeTimeout
        self.noiseResponderHandshakeTimeout = noiseResponderHandshakeTimeout
        self._noiseService = NoiseEncryptionService(
            keychain: keychain,
            ordinaryHandshakeTimeout: noiseHandshakeTimeout,
            ordinaryResponderHandshakeTimeout: noiseResponderHandshakeTimeout
        )

        configureNoiseServiceCallbacks(for: noiseService)
        refreshPeerIdentity()

        messageQueue.setSpecific(key: messageQueueKey, value: ())
        engineScheduler.activate(engineQueue: messageQueue)
        if self.gossipArchive != nil {
            privacyModeObserver = notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handlePrivacyModeChanged()
            }
        }
    }

    deinit {
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
    }

    // MARK: - Panic Lifecycle Gate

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

    // MARK: - Gossip Sync Lifecycle

    private func evaluateArchiveAccess() -> GossipSyncManager.ArchiveAccess {
        guard gossipArchive != nil else { return .unknown }
        let shouldPersist = lastShouldPersistHistory.withLock { state -> Bool in
            let current = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
            if !current {
                state = false
            }
            return current
        }
        guard shouldPersist else { return .disabled }
        guard !hasPendingGossipReset else { return .unknown }
        #if os(iOS)
        switch keychain.getIdentityKeyWithResult(forKey: "noiseStaticKey") {
        case .success, .itemNotFound:
            break
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            return .unknown
        }
        #endif
        let current = lastShouldPersistHistory.withLock { state -> Bool in
            let value = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
            state = value
            return value
        }
        guard current else { return .disabled }
        return hasPendingGossipReset ? .unknown : .enabled
    }

    /// Clearing the mesh timeline erases the archive behind it, so the cleared
    /// history is gone from disk rather than merely hidden from the timeline.
    func purgeAllArchivedPublicMessages() {
        let activeManager = stoppedArchiveLock.withLock { () -> GossipSyncManager? in
            if let manager = gossipSyncManager { return manager }
            wipeStoppedArchiveLocked()
            return nil
        }
        activeManager?.removeAllPublicMessages()
    }

    private func wipeStoppedArchiveLocked() {
        let deleted = gossipArchive?.wipe() ?? true
        if deleted {
            userDefaults.removeObject(forKey: GossipSyncManager.pendingArchiveDeletionKey)
        } else {
            userDefaults.set(true, forKey: GossipSyncManager.pendingArchiveDeletionKey)
        }
    }

    private var needsGossipArchiveRefresh: Bool {
        gossipArchiveAccessUnknown.withLock({ $0 })
            || userDefaults.bool(forKey: GossipSyncManager.pendingArchiveDeletionKey)
    }

    private func handlePrivacyModeChanged() {
        guard gossipArchive != nil, !isPanicSuspended else { return }
        let (shouldPersist, previousShouldPersist) = lastShouldPersistHistory.withLock { state -> (Bool, Bool) in
            let current = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
            let previous = state
            state = current
            return (current, previous)
        }
        guard previousShouldPersist != shouldPersist || needsGossipArchiveRefresh else { return }
        if !shouldPersist {
            let needsStoppedWipe = stoppedArchiveLock.withLock { () -> Bool in
                guard !isPanicSuspended else { return false }
                // Persist deletion intent before branching so a concurrent restart
                // or crash before mesh.sync drains never restores stale disk data.
                userDefaults.set(true, forKey: GossipSyncManager.pendingArchiveDeletionKey)
                gossipArchiveAccessUnknown.withLock { $0 = false }
                if let manager = gossipSyncManager {
                    manager.disableArchive()
                    return false
                }
                return true
            }
            if needsStoppedWipe {
                refreshGossipArchiveAsync()
            }
            return
        }
        refreshGossipArchiveAsync()
    }

    private func refreshGossipArchiveAsync() {
        guard gossipArchive != nil, !isPanicSuspended else { return }
        if let manager = gossipSyncManager {
            pendingGossipResetState.withLock { pendingReset in
                let resetWasPending = pendingReset
                manager.refreshArchiveAccess { [weak self] in
                    guard let self, !self.isPanicSuspended else { return nil }
                    let evaluated = self.evaluateArchiveAccess()
                    let resolved = (resetWasPending && evaluated == .enabled) ? .unknown : evaluated
                    self.gossipArchiveAccessUnknown.withLock { $0 = (resolved == .unknown) }
                    return resolved
                }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.stoppedArchiveLock.withLock {
                guard !self.isPanicSuspended, self.gossipSyncManager == nil else { return }
                if !PrivacyModeSettings.shouldPersistPrivateHistory(in: self.userDefaults)
                    || self.userDefaults.bool(forKey: GossipSyncManager.pendingArchiveDeletionKey) {
                    self.wipeStoppedArchiveLocked()
                }
            }
        }
    }

    private func stopAndWipeGossipArchive() {
        // Take and clear _gossipSyncManager under stoppedArchiveLock -> serviceRefsLock
        // so a concurrent restartGossipManager() cannot install a live manager past panic.
        let manager = stoppedArchiveLock.withLock { () -> GossipSyncManager? in
            gossipArchiveAccessUnknown.withLock { $0 = false }
            let current = serviceRefsLock.withLock { () -> GossipSyncManager? in
                let previous = _gossipSyncManager
                _gossipSyncManager = nil
                return previous
            }
            if current == nil {
                wipeStoppedArchiveLocked()
            }
            return current
        }
        manager?.stopAndWipeSynchronously()
    }

    func restartGossipManager() {
        guard !isPanicSuspended else { return }
        gossipSyncManager?.stop()

        let initialShouldPersist = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
        let initialAccess = evaluateArchiveAccess()
        let installed = stoppedArchiveLock.withLock { () -> GossipSyncManager? in
            guard !isPanicSuspended else { return nil }
            let manager = GossipSyncManager(
                myPeerID: myPeerID,
                config: GossipSyncManager.Config(),
                requestSyncManager: requestSyncManager,
                archive: gossipArchive,
                initialArchiveAccess: initialAccess,
                archiveDefaults: gossipArchive != nil ? userDefaults : nil,
                isSenderBlocked: { [weak self] senderID in
                    guard let self else { return false }
                    let peerID = PeerID(hexData: senderID)
                    if self.identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
                        .contains(where: { self.identityManager.isBlocked(fingerprint: $0.fingerprint) }) {
                        return true
                    }
                    return peerID.isShort && self.identityManager.getBlockedSocialIdentities()
                        .contains { $0.fingerprint.prefix(16).caseInsensitiveCompare(peerID.bare) == .orderedSame }
                }
            )
            manager.delegate = self
            if meshBackgroundEnabled {
                manager.boardPacketsProvider = { [weak self] in
                    self?.boardStore.syncCandidates() ?? []
                }
                manager.start()
            }
            gossipArchiveAccessUnknown.withLock { $0 = (initialAccess == .unknown) }
            gossipSyncManager = manager
            return manager
        }
        guard let manager = installed, !isPanicSuspended else { return }
        let currentShouldPersist = lastShouldPersistHistory.withLock { state -> Bool in
            let current = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
            state = current
            return current
        }
        guard currentShouldPersist != initialShouldPersist else { return }
        if currentShouldPersist {
            refreshGossipArchiveAsync()
        } else {
            stoppedArchiveLock.withLock {
                guard !isPanicSuspended, gossipSyncManager === manager else { return }
                userDefaults.set(true, forKey: GossipSyncManager.pendingArchiveDeletionKey)
                gossipArchiveAccessUnknown.withLock { $0 = false }
                manager.disableArchive()
            }
        }
    }

    #if os(iOS)
    func persistGossipArchiveNow() {
        gossipSyncManager?.persistNow()
    }
    #endif

    // MARK: - Panic Reset & Keychain Identity Reload

    func suspendForPanicReset() {
        setPanicSuspended(true)
        linkLayer.endBackgroundWakeWindow()
        noisePacketHandler.resetForPanic()
        stopAndWipeGossipArchive()
        stopServicesImmediatelyForPanic()
        onEngine {
            setPendingIdentityReload(false)
            setPendingGossipReset(false)
            noisePacketHandler.resetForPanic()
        }
        clearEmergencySessionState()
    }

    func completePanicReset(restartServices: Bool) {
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

    private func resetGossipForIdentityChangeLocked(peerID: PeerID, deferArchiveAccess: Bool) {
        if gossipArchive != nil {
            userDefaults.set(true, forKey: GossipSyncManager.pendingArchiveDeletionKey)
        }
        gossipSyncManager?.resetForIdentityChange(newPeerID: peerID, deferArchiveAccess: deferArchiveAccess)
    }

    func reloadIdentityFromKeychain(onlyIfPending: Bool = false, resetGossip: Bool = false) {
        let outcome: (didReload: Bool, didCompleteDeferredGossipReset: Bool) = onEngine {
            guard !isPanicSuspended else { return (false, false) }
            if onlyIfPending {
                guard hasPendingIdentityReload else { return (false, false) }
            }
            let hadPendingGossipReset = hasPendingGossipReset
            let shouldResetGossip = resetGossip || hadPendingGossipReset
            for account in ["noiseStaticKey", "ed25519SigningKey"] {
                switch keychain.getIdentityKeyWithResult(forKey: account) {
                case .success, .itemNotFound:
                    continue
                case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                    setPendingIdentityReload(true)
                    SecureLogger.warning("Keychain unavailable for \(account); deferring BLE identity reload", category: .keychain)
                    if shouldResetGossip {
                        setPendingGossipReset(true)
                        resetGossipForIdentityChangeLocked(peerID: myPeerID, deferArchiveAccess: true)
                    }
                    return (false, false)
                }
            }
            noisePacketHandler.resetForPanic()
            pendingNoiseSessionQueues.removeAll()
            ingressLinks.removeAll()
            verifiedDirectAnnounceOwners.removeAll()
            authenticatedHandshakePacketOwners.removeAll()
            linkAuth.removeAll()
            privateMediaSessions.panicReset()
            lastPrekeyBundleSentAt = nil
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
            let fellBackToEphemeral = reloaded.usesEphemeralStaticIdentityKey || reloaded.usesEphemeralSigningKey
            setPendingIdentityReload(fellBackToEphemeral)

            let didCompleteDeferredGossipReset = hadPendingGossipReset && !fellBackToEphemeral
            if shouldResetGossip {
                if fellBackToEphemeral {
                    setPendingGossipReset(true)
                    resetGossipForIdentityChangeLocked(peerID: myPeerID, deferArchiveAccess: true)
                } else {
                    resetGossipForIdentityChangeLocked(peerID: myPeerID, deferArchiveAccess: false)
                    setPendingGossipReset(false)
                }
            } else {
                // Enqueued before sendAnnounce so the new announce and prekey use the updated sender ID.
                gossipSyncManager?.updateLocalIdentity(myPeerID)
            }
            return (true, didCompleteDeferredGossipReset)
        }
        if !isPanicSuspended, gossipArchive != nil {
            if gossipSyncManager == nil, userDefaults.bool(forKey: GossipSyncManager.pendingArchiveDeletionKey) {
                stoppedArchiveLock.withLock {
                    if gossipSyncManager == nil { wipeStoppedArchiveLocked() }
                }
            } else if outcome.didCompleteDeferredGossipReset || needsGossipArchiveRefresh {
                refreshGossipArchiveAsync()
            }
        }
        guard outcome.didReload, !isPanicSuspended else { return }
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

    func retryPendingIdentityReloadIfNeeded() {
        // Called from main-thread unlock/foreground notifications: never block
        // on `messageQueue` (fast-return when idle; run actual retries async).
        guard !isPanicSuspended else { return }
        if hasPendingIdentityReload {
            messageQueue.async { [weak self] in
                self?.reloadIdentityFromKeychain(onlyIfPending: true)
            }
        }
        if gossipArchive != nil, needsGossipArchiveRefresh {
            refreshGossipArchiveAsync()
        }
    }

    func resetIdentityForPanic(
        currentNickname: String,
        restartServices: Bool = true
    ) {
        stopAndWipeGossipArchive()
        let panicReset = onEngine {
            noisePacketHandler.resetForPanic()
            pendingNoiseSessionQueues.removeAll()
            let transfers = outboundFragmentTransfers.removeAll()
            fragmentAssemblyBuffer.removeAll()
            pendingDirectedRelays.removeAll()
            ingressLinks.removeAll()
            verifiedDirectAnnounceOwners.removeAll()
            authenticatedHandshakePacketOwners.removeAll()
            pendingPrekeyBundles.removeAll()
            recentTrafficTracker.removeAll()
            scheduledRelays.cancelAll()
            linkAuth.removeAll()
            announceThrottle.reset()
            privateMediaSessions.panicReset()
            privateMediaTransferAdmissions.removeAll()
            requestSyncManager.removeAll()
            logRateLimiter.removeAll()
            lastPrekeyBundleSentAt = nil
            reconnectLogDebouncer.removeAll()
            return transfers
        }

        for entry in panicReset {
            entry.workItems.forEach { $0.cancel() }
            TransferProgressManager.shared.cancel(id: entry.id)
        }

        linkLayer.clearPendingBuffersAndRadioForPanic()
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                disconnectNotifyDebouncer.removeAll()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.disconnectNotifyDebouncer.removeAll()
            }
        }

        onEngine {
            setPendingIdentityReload(false)
            setPendingGossipReset(false)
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
        localIdentityState.setNickname(currentNickname)
        messageDeduplicator.reset()
        requestPeerDataPublish()
        if restartServices {
            restartGossipManager()
            startServices()
            sendAnnounce(forceSend: true)
        }
    }

    // MARK: - Core Messaging

    func sendMessage(
        _ content: String,
        mentions: [String] = [],
        to recipientID: PeerID? = nil,
        messageID: String? = nil,
        timestamp: Date? = nil
    ) {
        if DispatchQueue.getSpecific(key: messageQueueKey) == nil {
            messageQueue.async { [weak self] in
                self?.sendMessage(
                    content,
                    mentions: mentions,
                    to: recipientID,
                    messageID: messageID,
                    timestamp: timestamp
                )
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
        broadcastPacket(signedPacket)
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
}
