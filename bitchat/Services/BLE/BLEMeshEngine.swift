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
    // the link snapshot via `readLinkState`.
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

    private let serviceRefsLock = NSLock()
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
    // Trust gate for courier deposits: maps (depositor key, announce-verified?)
    // to a quota tier, or nil to reject. Main-actor policy because favorites
    // live on the main actor.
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
    // their owner's signing key. The latest bundle per owner is kept (bounded)
    // and attribution is tried again when that key arrives (engine-confined).
    var pendingPrekeyBundles: [PeerID: BitchatPacket] = [:]

    // Gateway mode: sink for received nostrCarrier packets, called on the main
    // actor after transport-level checks. `directedToUs` distinguishes an
    // uplink deposit addressed to this device from a downlink broadcast.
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
    private var _onVerifiedPeerAnnounce: (@Sendable (_ peerID: PeerID) -> Void)?
    var onVerifiedPeerAnnounce: (@Sendable (_ peerID: PeerID) -> Void)? {
        get { serviceRefsLock.withLock { _onVerifiedPeerAnnounce } }
        set { setServiceRef(\._onVerifiedPeerAnnounce, to: newValue) }
    }

    #if DEBUG
    var _test_onOutboundPacket: (@Sendable (BitchatPacket) -> Void)?
    /// May block a synthetic CoreBluetooth receive callback immediately
    /// before it hands a packet to `messageQueue`.
    var _test_beforeReceivePacketHandoff: (@Sendable () -> Void)?
    var _test_onReceivePacketHandoff: (@Sendable () -> Void)?
    var _test_onPrivateMediaSessionReconciled: (@Sendable (PeerID) -> Void)?
    /// May block in tests to hold the serial message queue immediately before
    /// the deferred private-media admission check.
    var _test_beforePrivateMediaDeferredSend: (@Sendable (String) -> Void)?
    /// May block the convergence-recovery callback on its global-queue thread
    /// before it enqueues onto `messageQueue`. Tests use this boundary to
    /// force the quarantine-restore handler to win the dispatch race.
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
    // Generation-bound private-media session state (lock-backed store: the
    // main actor answers the send policy from it synchronously, and noise
    // critical sections mutate it without re-entering the engine).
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
    /// Last `UIApplication.shared.backgroundTimeRemaining` sampled on the
    /// main thread, cached so bleQueue status logs can read it without ever
    /// dispatching to main.
    private var _cachedBackgroundTimeRemaining: TimeInterval = .greatestFiniteMagnitude
    var cachedBackgroundTimeRemaining: TimeInterval {
        get { backgroundTimeLock.withLock { _cachedBackgroundTimeRemaining } }
        set { backgroundTimeLock.withLock { _cachedBackgroundTimeRemaining = newValue } }
    }
    #endif
    #endif

    // MARK: - Lifecycle Gate

    private let panicLifecycleLock = NSLock()
    private var _isPanicSuspended: Bool
    private var panicLifecycleGeneration: UInt64 = 0

    // MARK: - Identity & Crypto

    private var _noiseService: NoiseEncryptionService
    var noiseService: NoiseEncryptionService {
        get { serviceRefsLock.withLock { _noiseService } }
        set { setServiceRef(\._noiseService, to: newValue) }
    }
    /// Injected so tests can make handshake timers unlosable and drive expiry
    /// deterministically; production always passes the security-constant defaults.
    private let noiseHandshakeTimeout: TimeInterval
    private let noiseResponderHandshakeTimeout: TimeInterval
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

    /// Sends one downward command. Inside `handleLinkEvent(_:)` the command
    /// waits in the batch and runs after the event turn; anywhere else it is
    /// applied at once. The admission calls (`writeOrEnqueueIfAccepted`,
    /// `notifyOrEnqueueIfAccepted`) do not use the batch, so inside an event
    /// turn they run before an effect that was emitted ahead of them.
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

    private var _gossipSyncManager: GossipSyncManager?
    var gossipSyncManager: GossipSyncManager? {
        get { serviceRefsLock.withLock { _gossipSyncManager } }
        set { setServiceRef(\._gossipSyncManager, to: newValue) }
    }
    let requestSyncManager = RequestSyncManager()
    /// Whether real CoreBluetooth managers exist. When false (unit tests) the
    /// gossip archive and the periodic gossip-sync timers stay off: there is
    /// no mesh to sync with, and the sign/broadcast churn keeps the test
    /// process busy and aggravates flaky exit hangs.
    private let meshBackgroundEnabled: Bool

    // MARK: - Peer Publish Coalescing

    private let peerPublishCoalescerLock = NSLock()
    private var peerPublishCoalescer = BLEPeerPublishCoalescer()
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
            // Board posts sync from the board store (their retention owner) so
            // deleted/expired posts drop out of rounds immediately.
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

    /// Close radio admission before the panic wipe clears the app's stores.
    /// CoreBluetooth callbacks consult the same gate and cannot restart scan
    /// or advertising while the full panic transaction is incomplete.
    func suspendForPanicReset() {
        setPanicSuspended(true)
        linkLayer.endBackgroundWakeWindow()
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
            setPendingIdentityReload(false)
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

    /// Atomically reloads `NoiseEncryptionService` from Keychain after an
    /// identity restore or Mac ↔ iPhone device link (preserving the newly
    /// imported Curve25519 static key and Ed25519 signing key).
    func reloadIdentityFromKeychain(onlyIfPending: Bool = false) {
        let didReload: Bool = onEngine {
            guard !isPanicSuspended else { return false }
            if onlyIfPending {
                guard hasPendingIdentityReload else { return false }
            }
            for account in ["noiseStaticKey", "ed25519SigningKey"] {
                switch keychain.getIdentityKeyWithResult(forKey: account) {
                case .success, .itemNotFound:
                    continue
                case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                    setPendingIdentityReload(true)
                    SecureLogger.warning("Keychain unavailable for \(account); deferring BLE identity reload", category: .keychain)
                    return false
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
            setPendingIdentityReload(reloaded.usesEphemeralStaticIdentityKey || reloaded.usesEphemeralSigningKey)
            return true
        }
        guard didReload, !isPanicSuspended else { return }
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
            privateMediaTransferAdmissions.removeAll()
            requestSyncManager.removeAll()
            logRateLimiter.removeAll()
            // Let the post-panic identity publish its fresh bundle promptly.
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

        // The crypto-service replacement and the derived identity swap must be
        // one atomic unit with respect to messageQueue senders: a queued send
        // must never observe the new Noise service alongside the old peer ID
        // (it would sign with the new identity while carrying the old sender).
        // refreshPeerIdentity() executes inline here via its re-entrancy check.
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
