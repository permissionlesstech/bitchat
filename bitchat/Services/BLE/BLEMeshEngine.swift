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
    /// Advances when a reload replaces the saved identity keys.
    private var identityGeneration: UInt64 = 0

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

    private var hasPendingIdentityReload: Bool {
        pendingIdentityReloadState.withLock { $0 }
    }

    private func setPendingIdentityReload(_ pending: Bool) {
        pendingIdentityReloadState.withLock { $0 = pending }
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
        engineScheduler: BLEEngineScheduling
    ) {
        self.linkLayer = linkLayer
        self.recentTrafficTracker = recentTrafficTracker
        self.logRateLimiter = logRateLimiter
        self.engineScheduler = engineScheduler
        self.keychain = keychain
        self.idBridge = idBridge
        self.identityManager = identityManager
        self.meshBackgroundEnabled = meshBackgroundEnabled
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

    /// The panic lifecycle and the identity that an app event belongs to.
    struct DeliveryGeneration {
        let panic: UInt64
        let identity: UInt64
    }

    func captureDeliveryGeneration() -> DeliveryGeneration? {
        panicLifecycleLock.withLock {
            _isPanicSuspended
                ? nil
                : DeliveryGeneration(panic: panicLifecycleGeneration, identity: identityGeneration)
        }
    }

    func isCurrentDeliveryGeneration(_ generation: DeliveryGeneration) -> Bool {
        panicLifecycleLock.withLock {
            !_isPanicSuspended
                && panicLifecycleGeneration == generation.panic
                && identityGeneration == generation.identity
        }
    }

    private func advanceIdentityGeneration() {
        panicLifecycleLock.withLock { identityGeneration &+= 1 }
    }

    // MARK: - Gossip Sync Lifecycle

    func restartGossipManager() {
        guard !isPanicSuspended else { return }
        gossipSyncManager?.stop()

        let config = GossipSyncManager.Config()
        let archive = meshBackgroundEnabled ? GossipMessageArchive() : nil
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: requestSyncManager,
            archive: archive
        )
        manager.delegate = self
        if meshBackgroundEnabled {
            manager.boardPacketsProvider = { [weak self] in
                self?.boardStore.syncCandidates() ?? []
            }
            manager.start()
        }
        gossipSyncManager = manager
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
        gossipSyncManager?.stopAndWipeSynchronously()
        gossipSyncManager = nil
        stopServicesImmediatelyForPanic()
        onEngine {
            setPendingIdentityReload(false)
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
    func reloadIdentityFromKeychain(onlyIfPending: Bool = false) {
        let reloadResult: (
            didReloadIdentity: Bool,
            didReloadPrekeys: Bool,
            transfers: [(id: String, workItems: [DispatchWorkItem])],
            pingTimeouts: [DispatchWorkItem]
        ) = onEngine {
            guard !isPanicSuspended else { return (false, false, [], []) }
            if onlyIfPending {
                guard hasPendingIdentityReload else { return (false, false, [], []) }
            }
            switch noiseService.evaluateKeychainIdentityReloadDisposition() {
            case .unreadable:
                setPendingIdentityReload(true)
                SecureLogger.warning(
                    "Keychain unavailable; deferring BLE identity reload and preserving active BLE identity",
                    category: .keychain
                )
                return (false, false, [], [])
            case .unchanged:
                setPendingIdentityReload(false)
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
            if Self.replacesSavedIdentity(old: noiseService, new: reloaded) {
                // The app cleared its stores before this reload. Events that
                // still wait for the main actor would fill them again.
                advanceIdentityGeneration()
            }
            noiseService = reloaded
            configureNoiseServiceCallbacks(for: reloaded)
            refreshPeerIdentity()
            selfBroadcastTracker.removeAll()
            announceThrottle.reset()
            setPendingIdentityReload(reloaded.usesEphemeralStaticIdentityKey || reloaded.usesEphemeralSigningKey)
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

        linkLayer.resetForIdentityRotation()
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

    /// A key held only in memory (locked Keychain at launch) gives way to the
    /// saved key of the same person. That is not a new identity.
    private static func replacesSavedIdentity(
        old: NoiseEncryptionService,
        new: NoiseEncryptionService
    ) -> Bool {
        let staticKeyReplaced = !old.usesEphemeralStaticIdentityKey
            && !new.usesEphemeralStaticIdentityKey
            && old.getStaticPublicKeyData() != new.getStaticPublicKeyData()
        let signingKeyReplaced = !old.usesEphemeralSigningKey
            && !new.usesEphemeralSigningKey
            && old.getSigningPublicKeyData() != new.getSigningPublicKeyData()
        return staticKeyReplaced || signingKeyReplaced
    }

    func retryPendingIdentityReloadIfNeeded() {
        // Called from main-thread unlock/foreground notifications: never block
        // on `messageQueue` (fast-return when idle; run actual retries async).
        guard hasPendingIdentityReload, !isPanicSuspended else { return }
        messageQueue.async { [weak self] in
            self?.reloadIdentityFromKeychain(onlyIfPending: true)
        }
    }

    func resetIdentityForPanic(
        currentNickname: String,
        restartServices: Bool = true
    ) {
        gossipSyncManager?.stopAndWipeSynchronously()
        gossipSyncManager = nil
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
