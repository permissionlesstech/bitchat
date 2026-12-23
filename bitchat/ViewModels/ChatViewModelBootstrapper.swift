import BitFoundation
import BitLogger
import Combine
import Foundation

struct ChatViewModelServiceBundle {
    let commandProcessor: CommandProcessor
    let messageRouter: MessageRouter
    let privateChatManager: PrivateChatManager
    let unifiedPeerService: UnifiedPeerService
    let autocompleteService: AutocompleteService
    let deduplicationService: MessageDeduplicationService
    let publicMessagePipeline: PublicMessagePipeline

    @MainActor
    init(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        meshService: Transport,
        favoritesService: FavoritesPersistenceService = .shared,
        outboxStore: MessageOutboxStore? = nil,
        nostrTransport: NostrTransport? = nil
    ) {
        let commandProcessor = CommandProcessor(identityManager: identityManager)
        let privateChatManager = PrivateChatManager(meshService: meshService)
        let unifiedPeerService = UnifiedPeerService(
            meshService: meshService,
            identityManager: identityManager,
            favoritesService: favoritesService
        )
        struct WeakTransportBox: @unchecked Sendable {
            weak var value: Transport?
        }
        let meshBox = WeakTransportBox(value: meshService)
        let nostrTransport = nostrTransport ?? NostrTransport(keychain: keychain, idBridge: idBridge)
        nostrTransport.senderPeerIDProvider = {
            meshBox.value?.myPeerID ?? PeerID(str: "")
        }
        let messageRouter = MessageRouter(
            transports: [meshService, nostrTransport],
            outboxStore: outboxStore
        )
        messageRouter.isFavoriteRecipientBlocked = { [weak unifiedPeerService] peerID, nostrNpub in
            ChatViewModelBootstrapper.isFavoriteRecipientBlocked(
                peerID: peerID,
                nostrNpub: nostrNpub,
                identityManager: identityManager,
                unifiedPeerService: unifiedPeerService,
                nostrPeerRouteStore: nil
            )
        }

        self.commandProcessor = commandProcessor
        self.messageRouter = messageRouter
        self.privateChatManager = privateChatManager
        self.unifiedPeerService = unifiedPeerService
        self.autocompleteService = AutocompleteService()
        // Persist processed gift-wrap event IDs: NIP-59 randomizes their
        // timestamps, so the 24h-lookback DM subscriptions redeliver the same
        // events on every launch and only a cross-launch record stops the
        // reprocessing (re-sent DELIVERED bursts, phantom-ack noise).
        self.deduplicationService = MessageDeduplicationService(nostrEventStore: NostrProcessedEventStore())
        self.publicMessagePipeline = PublicMessagePipeline()
    }
}

@MainActor
final class ChatViewModelBootstrapper {
    private weak var viewModel: ChatViewModel?

    init(viewModel: ChatViewModel) {
        self.viewModel = viewModel
    }

    /// One-time migration from legacy plaintext `UserDefaults["sentReadReceipts"]`.
    /// Read receipts are now sealed inside `EncryptedHistoryStore` alongside private
    /// history so Stealth/RAM-only mode never leaves message IDs on disk. Any legacy
    /// plaintext key is always scrubbed from `UserDefaults`; its IDs are only loaded
    /// into memory when private history persistence is enabled.
    static func loadPersistedReadReceipts(userDefaults: UserDefaults = .standard) -> Set<String> {
        defer {
            if userDefaults.object(forKey: "sentReadReceipts") != nil {
                userDefaults.removeObject(forKey: "sentReadReceipts")
            }
        }
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults),
              let data = userDefaults.data(forKey: "sentReadReceipts"),
              let receipts = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(receipts)
    }

    /// Earlier builds saved mesh sightings (a salt and salted peer hashes) and
    /// the removed Location Notes switch under these keys. Nothing reads them
    /// now, so launch and panic wipe delete them.
    static func deleteRetiredUserDefaults(from userDefaults: UserDefaults) {
        for key in [
            "meshSightings.dayKey",
            "meshSightings.salt",
            "meshSightings.hashes",
            "meshSightings.lastSeenAt",
            "locationNotes.enabled"
        ] {
            userDefaults.removeObject(forKey: key)
        }
    }

    static func isFavoriteRecipientBlocked(
        peerID: PeerID,
        nostrNpub: String?,
        identityManager: SecureIdentityStateManagerProtocol,
        unifiedPeerService: UnifiedPeerService?,
        nostrPeerRouteStore: NostrPeerRouteStore?,
        verifiedGroupNostrPubkeys: ((PeerID, String?) -> [String])? = nil,
        favoritesService: FavoritesPersistenceService = .shared
    ) -> Bool {
        let noiseKey = peerID.noiseKey.flatMap {
            $0.count == FavoritesPersistenceService.expectedNoiseKeyLength ? $0 : nil
        }
        if let noiseKey,
           identityManager.isBlocked(fingerprint: noiseKey.sha256Fingerprint()) {
            return true
        }
        let resolvedFingerprint = unifiedPeerService?.getFingerprint(for: peerID)
            ?? noiseKey?.sha256Fingerprint()
        if let resolvedFingerprint,
           identityManager.isBlocked(fingerprint: resolvedFingerprint) {
            return true
        }
        if identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID).contains(where: {
            identityManager.isBlocked(fingerprint: $0.fingerprint)
        }) {
            return true
        }

        let favoriteForPeer: FavoritesPersistenceService.FavoriteRelationship? = {
            if let noiseKey, let rel = favoritesService.getFavoriteStatus(for: noiseKey) {
                return rel
            }
            if peerID.prefix == .empty, peerID.isShort,
               let rel = favoritesService.getFavoriteStatus(forPeerID: peerID) {
                return rel
            }
            if let resolvedFingerprint {
                return favoritesService.favorite(forFingerprint: resolvedFingerprint)?.relationship
            }
            return nil
        }()
        let routeNostrHex = nostrPeerRouteStore?.nostrPubkeyHex(forPeerID: peerID)
            ?? resolvedFingerprint.flatMap { nostrPeerRouteStore?.route(forFingerprint: $0)?.nostrPubkeyHex }
        let geoNostrHex = peerID.isGeoDM ? peerID.bare : nil

        var candidateNostrKeys: [String?] = [
            nostrNpub,
            routeNostrHex,
            favoriteForPeer?.peerNostrPublicKey,
            geoNostrHex
        ]
        if let verifiedGroupKeys = verifiedGroupNostrPubkeys?(peerID, resolvedFingerprint) {
            candidateNostrKeys.append(contentsOf: verifiedGroupKeys.map(Optional.some))
        }
        for candidate in candidateNostrKeys {
            if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: candidate),
               identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex) {
                return true
            }
        }
        return false
    }

    func configure() {
        wireServiceGraph()
        bindFeatureObjectChanges()
        loadPersistedViewState()
        configureTransport()
        startRuntimeServices()
        bindPeerService()
        configureNoiseCallbacks()
        bindTransferProgress()
        configureGeoChannels()
        configureGateway()
        configureBridge()
        configureBridgeCourier()
        configureTriBandRadio()
        bindTeleportState()
        registerObservers()
    }
}

private extension ChatViewModelBootstrapper {
    func wireServiceGraph() {
        guard let viewModel else { return }
        LocalWebOfTrustService.shared.configure(
            identityManager: viewModel.identityManager,
            nostrPeerRouteStore: viewModel.nostrPeerRouteStore
        )
        NostrFollowsStore.shared.configureContactRoutesStore(viewModel.nostrPeerRouteStore)
        viewModel.privateChatManager.conversationStore = viewModel.conversations
        viewModel.privateChatManager.unifiedPeerService = viewModel.unifiedPeerService
        viewModel.privateChatManager.resolveStablePeerID = { [weak viewModel] shortPeerID in
            guard let viewModel, shortPeerID.isShort else { return nil }
            if let cached = viewModel.cachedStablePeerID(for: shortPeerID), cached.isNoiseKeyHex {
                return cached
            }
            if let fav = FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: shortPeerID),
               fav.peerNoisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return PeerID(hexData: fav.peerNoisePublicKey)
            }
            if let route = viewModel.nostrPeerRouteStore.routes.values.first(where: {
                PeerID(publicKey: $0.peerNoisePublicKey) == shortPeerID
            }) {
                return PeerID(hexData: route.peerNoisePublicKey)
            }
            if let noiseKey = viewModel.resolveKnownNoiseKey(forShortPeerID: shortPeerID) {
                return PeerID(hexData: noiseKey)
            }
            return nil
        }
        viewModel.privateChatManager.resolveAccountNostrPeerID = { [weak viewModel] peerID in
            viewModel?.peerIdentityCoordinator.accountNostrPeerID(for: peerID)
        }
        viewModel.privateChatManager.migrateDisappearingTimer = { [weak viewModel] sourcePeerID, targetPeerID in
            guard let viewModel else { return }
            viewModel.encryptedHistoryStore.migrateTimer(from: sourcePeerID, to: targetPeerID)
            viewModel.pruneExpiredPrivateMessages(for: targetPeerID)
            viewModel.scheduleNextExpirationSweep()
        }
        viewModel.privateChatManager.carryReadRecords = { [weak viewModel] sourcePeerID, targetPeerID in
            viewModel?.carryReadRecords(from: sourcePeerID, to: targetPeerID)
        }
        viewModel.unifiedPeerService.messageRouter = viewModel.messageRouter
        viewModel.unifiedPeerService.configureNostrPeerRouteStore(viewModel.nostrPeerRouteStore)
        viewModel.unifiedPeerService.additionalVerifiedNostrPubkeys = { [weak viewModel] peerID, fingerprint in
            viewModel?.verifiedGroupMemberNostrPubkeys(for: peerID, resolvedFingerprint: fingerprint) ?? []
        }
        let identityManager = viewModel.identityManager
        viewModel.messageRouter.isFavoriteRecipientBlocked = { [weak viewModel] peerID, nostrNpub in
            ChatViewModelBootstrapper.isFavoriteRecipientBlocked(
                peerID: peerID,
                nostrNpub: nostrNpub,
                identityManager: identityManager,
                unifiedPeerService: viewModel?.unifiedPeerService,
                nostrPeerRouteStore: viewModel?.nostrPeerRouteStore,
                verifiedGroupNostrPubkeys: { peerID, fingerprint in
                    viewModel?.verifiedGroupMemberNostrPubkeys(for: peerID, resolvedFingerprint: fingerprint) ?? []
                }
            )
        }
        // Surface silent outbox drops (attempt cap, TTL expiry, overflow
        // eviction) as a visible failure. The store's no-downgrade rule does
        // not cover `.failed` over confirmed receipts, so guard here: a drop
        // of an already-delivered/read message (e.g. a stale retained copy)
        // must not downgrade its status.
        viewModel.messageRouter.onMessageDropped = { [weak viewModel] messageID, peerID in
            guard let viewModel else { return }
            switch viewModel.conversations.deliveryStatus(forMessageID: messageID) {
            case .delivered, .read:
                // Field proof of the no-downgrade guard: the drop arrived
                // after a confirmed receipt, so the `.failed` write is
                // deliberately skipped.
                SecureLogger.warning(
                    "📤 Router dropped message \(messageID.prefix(8))… for \(peerID.id.prefix(8))… → .failed skipped (already delivered/read)",
                    category: .session
                )
            default:
                SecureLogger.warning(
                    "📤 Router dropped message \(messageID.prefix(8))… for \(peerID.id.prefix(8))… → marked failed",
                    category: .session
                )
                viewModel.conversations.setDeliveryStatus(
                    .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message")),
                    forMessageID: messageID
                )
            }
        }
        // A message with no reachable transport that was handed to a physical
        // BLE courier shows a distinct "carried" state instead of sitting in
        // "sending" forever. Never downgrade a live send or confirmed receipt:
        // a courier copy can race direct/Nostr delivery.
        viewModel.messageRouter.onMessageCarried = { [weak viewModel] messageID, peerID in
            guard let viewModel else { return }
            switch viewModel.conversations.deliveryStatus(forMessageID: messageID) {
            case .sent, .delivered, .read:
                break
            default:
                SecureLogger.debug(
                    "📦 Message \(messageID.prefix(8))… for \(peerID.id.prefix(8))… handed to courier → marked carried",
                    category: .session
                )
                viewModel.conversations.setDeliveryStatus(.carried, forMessageID: messageID)
            }
        }
        // When a queued/offline DM flushes onto a newly available transport
        // (BLE reconnect, Nostr relay recovery, or bridge drop relay OK),
        // advance `.sending`/`.carried` → `.sent` (ConversationStore's
        // no-downgrade rule protects `.delivered`/`.read`).
        viewModel.messageRouter.onMessageSent = { [weak viewModel] messageID, _ in
            guard let viewModel else { return }
            _ = viewModel.conversations.setDeliveryStatus(.sent, forMessageID: messageID)
        }
        // Offline → online DM handoff: flush retained outbox messages, retry
        // bridge courier drops, flush queued hybrid group Nostr deliveries,
        // flush queued GeoDMs, ensure the gift-wrap inbox subscription is
        // registered, and emit any deferred read receipts for the currently
        // viewed chat the moment a DM-capable Nostr relay connects.
        if let nostrTransport = viewModel.messageRouter.nostrTransport {
            viewModel.configureNostrAckCallbacks(on: nostrTransport)
            nostrTransport.onRelayConnectivityChanged = { [weak viewModel] connected in
                guard let viewModel else { return }
                guard connected else {
                    viewModel.groupCoordinator.didDisconnectNostrRelay()
                    return
                }
                Self.flushNostrConnectivityRecovery(for: viewModel, includeRouterOutbox: true)
            }
        }
        viewModel.commandProcessor.contextProvider = viewModel
        viewModel.commandProcessor.meshService = viewModel.meshService
        viewModel.participantTracker.configure(context: viewModel)
    }

    func bindFeatureObjectChanges() {
        guard let viewModel else { return }
        // The tracker publishes on the main actor. Prune against that
        // publication immediately: a delayed empty roster from a channel
        // switch could otherwise erase a new badge before the next batch
        // publishes. Keep nicknames for authors of replayed messages.
        viewModel.participantTracker.onVisiblePeopleChanged = { [weak viewModel] people in
            viewModel?.locationPresenceStore.retainTeleportedGeo(keeping: Set(people.map(\.id)))
        }
        viewModel.locationPresenceStore.retainTeleportedGeo(
            keeping: Set(viewModel.participantTracker.visiblePeople.map(\.id))
        )

        // Keep Nostr network activation, supplemental 1:1 Nostr routes, and
        // default DM relays alive whenever the user belongs to a multi-member
        // encrypted group or has mutual-DM Nostr routes.
        let syncGroupState: @MainActor () -> Void = { [weak viewModel] in
            guard let viewModel else { return }
            if viewModel.groupStore.groups.contains(where: { $0.members.count > 1 }) {
                viewModel.groupCoordinator.refreshMemberNostrRoutingFromFavorites()
            }
            if viewModel.groupStore.hasCompleteRosterState {
                viewModel.groupCoordinator.flushPendingNostrDeliveries()
            }
            viewModel.syncDirectNostrRoutes()
        }
        ObservationToken.observe { [weak viewModel] in
            guard let viewModel else { return }
            _ = viewModel.groupStore.groups
            _ = viewModel.groupStore.locallyParticipatedGroupIDs
            _ = viewModel.groupStore.verifiedMemberBindingsByGroupID
        } onChange: {
            syncGroupState()
        }
        .store(in: &viewModel.observations)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                syncGroupState()
            }
        }

        ObservationToken.observe { [weak viewModel] in
            _ = viewModel?.nostrPeerRouteStore.routes
        } onChange: { [weak viewModel] in
            viewModel?.syncDirectNostrRoutes()
        }
        .store(in: &viewModel.observations)

        NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)
            .sink { [weak viewModel] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let viewModel, !viewModel.isPanicResetting else { return }
                        viewModel.messageRouter.pruneBlockedPendingFavoriteNotifications()
                        viewModel.syncDirectNostrRoutes()
                    }
                } else {
                    Task { @MainActor [weak viewModel] in
                        guard let viewModel, !viewModel.isPanicResetting else { return }
                        viewModel.messageRouter.pruneBlockedPendingFavoriteNotifications()
                        viewModel.syncDirectNostrRoutes()
                    }
                }
            }
            .store(in: &viewModel.cancellables)

        NotificationCenter.default.publisher(for: SecureIdentityStateManager.identityStateDidRecoverNotification)
            .sink { [weak viewModel] notification in
                let senderID = notification.userInfo?[SecureIdentityStateManager.managerIDUserInfoKey] as? ObjectIdentifier
                let deliver: @MainActor @Sendable () -> Void = { [weak viewModel] in
                    guard let viewModel else { return }
                    if let senderID, senderID != ObjectIdentifier(viewModel.identityManager as AnyObject) {
                        return
                    }
                    viewModel.handleIdentityStateRecovered()
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(deliver)
                } else {
                    DispatchQueue.main.async(execute: deliver)
                }
            }
            .store(in: &viewModel.cancellables)
    }

    func loadPersistedViewState() {
        guard let viewModel else { return }
        Self.deleteRetiredUserDefaults(from: viewModel.userDefaults)
        viewModel.loadNickname()
        viewModel.loadVerifiedFingerprints()
    }

    func configureTransport() {
        guard let viewModel else { return }
        viewModel.meshService.eventDelegate = viewModel

        let initialDelay = TransportConfig.uiStartupInitialDelaySeconds
        Task { @MainActor [weak viewModel] in
            if initialDelay > 0 {
                try? await Task.sleep(for: .seconds(initialDelay))
            }
            _ = viewModel?.getMyFingerprint()
        }

        viewModel.meshService.setNickname(viewModel.nickname)
    }

    func startRuntimeServices() {
        guard let viewModel else { return }
        viewModel.meshService.startServices()

        viewModel.publicMessagePipeline.delegate = viewModel.publicConversationCoordinator

        loadArchivedEchoes()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak viewModel] in
            guard let viewModel,
                  let radio = viewModel.meshService as? BluetoothStateReporting else { return }
            viewModel.updateBluetoothState(radio.getCurrentBluetoothState())
        }

        viewModel.nostrRelayManager = NostrRelayManager.shared
        viewModel.syncDirectNostrRoutes()
        viewModel.messageRouter.flushAllOutbox()
        viewModel.groupCoordinator.refreshMemberNostrRoutingFromFavorites()
        viewModel.groupOutboxStore?.setOnEntriesRestored { [weak viewModel] in
            viewModel?.groupCoordinator.flushPendingNostrDeliveries()
        }
        viewModel.groupCoordinator.flushPendingNostrDeliveries()
        viewModel.privateConversationCoordinator.flushPendingGeohashDMs()

        Task { @MainActor [weak viewModel] in
            guard let viewModel else { return }
            try? await Task.sleep(
                nanoseconds: UInt64(TransportConfig.uiStartupPhaseDurationSeconds * 1_000_000_000)
            )
            viewModel.isStartupPhase = false
        }
    }

    /// Surfaces the carried store-and-forward window (up to 6h of public
    /// mesh messages, persisted across restarts) as dimmed "heard here
    /// earlier" rows, so the mesh timeline opens with the place's memory
    /// instead of a void. The archive restore runs async on the sync queue
    /// right after transport start, so give it a beat before asking.
    private func loadArchivedEchoes() {
        guard let viewModel else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + TransportConfig.uiArchivedEchoLoadDelaySeconds) { [weak viewModel] in
            guard let viewModel,
                  let archive = viewModel.meshService as? MeshPublicArchiving else { return }
            archive.collectArchivedPublicMessages { [weak viewModel] allArchived in
                guard let viewModel else { return }
                // A previous /clear dismissed everything heard up to its
                // watermark; only newer archive entries come back. Blocking a
                // peer purges their carried messages from the archive at
                // block time (when the fingerprint↔peerID mapping is known);
                // the filter here is defense-in-depth for entries that slip
                // past the purge (e.g. re-synced from a nearby peer), and it
                // only resolves connected peers or favorites.
                let clearedThrough = MeshEchoSettings.clearedThrough(in: viewModel.userDefaults) ?? .distantPast
                let archived = allArchived.filter {
                    $0.timestamp > clearedThrough && !viewModel.isPeerBlocked($0.senderPeerID)
                }
                guard !archived.isEmpty else { return }
                // Seed only an untouched timeline: with live rows already
                // present (or after /clear) splicing history back in would
                // be wrong.
                guard viewModel.conversations.conversationsByID[.mesh]?.messages.isEmpty != false else { return }

                for item in archived {
                    let echo = BitchatMessage(
                        id: BitchatMessage.archivedEchoIDPrefix + item.packetIdHex,
                        sender: item.senderNickname,
                        content: item.content,
                        timestamp: item.timestamp,
                        isRelay: false,
                        senderPeerID: item.senderPeerID
                    )
                    viewModel.publicConversationCoordinator.registerArchivedEcho(
                        senderPeerID: item.senderPeerID,
                        timestamp: item.timestamp,
                        content: item.content
                    )
                    _ = viewModel.appendPublicMessage(echo, to: .mesh)
                }

                if let firstTimestamp = archived.map(\.timestamp).min() {
                    // Echo-prefixed ID so the divider joins the tinted,
                    // dimmed echo block in the timeline.
                    let divider = BitchatMessage(
                        id: BitchatMessage.archivedEchoIDPrefix + "divider",
                        sender: "system",
                        content: String(localized: "content.echoes.divider", comment: "System line shown above dimmed archived messages replayed on the mesh timeline at launch"),
                        timestamp: firstTimestamp.addingTimeInterval(-1),
                        isRelay: false
                    )
                    _ = viewModel.appendPublicMessage(divider, to: .mesh)
                }
            }
        }
    }

    func bindPeerService() {
        guard let viewModel else { return }
        let syncPeers: @MainActor () -> Void = { [weak viewModel] in
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                let peers = viewModel.unifiedPeerService.peers

                viewModel.allPeers = peers

                var uniquePeers: [PeerID: BitchatPeer] = [:]
                for peer in peers {
                    if uniquePeers[peer.peerID] == nil {
                        uniquePeers[peer.peerID] = peer
                    } else {
                        SecureLogger.warning(
                            "⚠️ Duplicate peer ID detected: \(peer.peerID) (\(peer.displayName))",
                            category: .session
                        )
                    }
                }
                viewModel.peerIndex = uniquePeers

                if viewModel.hasTrackedPrivateChatSelection {
                    viewModel.updatePrivateChatPeerIfNeeded()
                }
            }
        }
        ObservationToken.observe({ [weak viewModel] in
            guard let viewModel else { return }
            _ = viewModel.unifiedPeerService.peers
            _ = viewModel.unifiedPeerService.peersRevision
        }, emitInitial: true) {
            syncPeers()
        }
        .store(in: &viewModel.observations)
    }

    func configureNoiseCallbacks() {
        viewModel?.setupNoiseCallbacks()
    }

    func bindTransferProgress() {
        guard let viewModel else { return }
        TransferProgressManager.shared.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak viewModel] event in
                MainActor.assumeIsolated {
                    viewModel?.handleTransferEvent(event)
                }
            }
            .store(in: &viewModel.cancellables)
    }

    func configureGeoChannels() {
        guard let viewModel else { return }
        viewModel.geoChannelCoordinator = GeoChannelCoordinator(
            locationManager: viewModel.locationManager,
            context: viewModel
        )
        NotificationCenter.default.publisher(for: .geoRelayDirectoryDidRefresh)
            .receive(on: DispatchQueue.main)
            .sink { [weak viewModel] _ in
                MainActor.assumeIsolated {
                    guard let viewModel else { return }
                    viewModel.nostrCoordinator.subscriptions.ensureCurrentGeohashSubscribed()
                    viewModel.nostrCoordinator.subscriptions.retryPendingSamplingSubscriptions()
                }
            }
            .store(in: &viewModel.cancellables)
    }

    private static func publishToGeoRelays(
        event: NostrEvent,
        geohash: String,
        logPrefix: String,
        queueIfDisconnected: Bool = true,
        requiresLocationAuthorization: Bool = false,
        closestRelays: @MainActor (String, Int) -> [String] = { GeoRelayDirectory.shared.closestRelays(toGeohash: $0, count: $1) },
        relayManager: NostrRelayManager = .shared
    ) {
        let relays = closestRelays(geohash, TransportConfig.nostrGeoRelayCount)
        // Refuse rather than publish to default relays no geo subscriber reads.
        guard !relays.isEmpty else {
            SecureLogger.warning("\(logPrefix): no geo relays for #\(geohash); not publishing", category: .session)
            return
        }
        relayManager.sendEvent(
            event,
            to: relays,
            queueIfDisconnected: queueIfDisconnected,
            requiresLocationAuthorization: requiresLocationAuthorization
        )
    }

    /// Wires the gateway-mode policy layer (`GatewayService`) to the mesh
    /// transport, the relay manager, and the inbound Nostr pipeline. All
    /// dependencies are closures so the service stays unit-testable with
    /// fakes.
    func configureGateway() {
        // Gateway mode bridges BLE mesh <-> Nostr; a mock transport (tests)
        // has no carrier packets to bridge.
        guard let viewModel, let bleService = viewModel.meshService as? MeshBridgingTransport else { return }
        let gateway = GatewayService.shared

        gateway.publishToRelays = { event, geohash in
            Self.publishToGeoRelays(event: event, geohash: geohash, logPrefix: "🌐 Gateway")
        }
        gateway.publishToDefaultRelays = { event in
            NostrRelayManager.shared.sendEvent(event, isolationContext: .nostrDM)
        }
        gateway.broadcastToMesh = { [weak bleService] payload in
            bleService?.broadcastNostrCarrier(payload)
        }
        gateway.sendToGatewayPeer = { [weak bleService] payload, peer in
            bleService?.sendNostrCarrier(payload, to: peer) ?? false
        }
        gateway.availableGatewayPeers = { [weak bleService] in
            bleService?.reachableGatewayPeers() ?? []
        }
        gateway.relaysConnected = { NostrRelayManager.shared.isConnected }
        gateway.networkActivationAllowed = { NetworkActivationService.shared.activationAllowed }
        gateway.currentGeohash = { [weak viewModel] in viewModel?.currentGeohash }
        // Carried events enter the same pipeline as relay-received events so
        // blocking, rate limits, dedup, and rendering behave identically.
        gateway.injectInbound = { [weak viewModel] event in
            viewModel?.handleNostrEvent(event)
        }
        gateway.injectFeedInbound = { event, geohash in
            LocationNotesPool.shared.injectCarriedEvent(event, geohash: geohash)
        }
        // The capability bit is advertised ONLY while the toggle is on; a
        // change forces a re-announce so peers learn promptly.
        gateway.onEnabledChanged = { [weak bleService] enabled in
            bleService?.setLocalCapability(.gateway, enabled: enabled)
        }
        bleService.onNostrCarrierPacket = { payload, from, directedToUs in
            // One decode, two policy engines: geohash-channel carriers go to
            // the gateway, mesh-bridge carriers to the bridge.
            guard let carrier = NostrCarrierPacket.decode(payload) else {
                SecureLogger.debug("🌐 Gateway: dropping undecodable carrier from \(from.id.prefix(8))…", category: .session)
                return
            }
            switch carrier.direction {
            case .toGateway, .fromGateway:
                GatewayService.shared.handleMeshCarrier(payload, from: from, directedToUs: directedToUs)
            case .toBridge, .fromBridge:
                BridgeService.shared.handleMeshCarrier(carrier, from: from, directedToUs: directedToUs)
            }
        }

        // Uplinks deposited while relays were unreachable flush on reconnect.
        // Deduplicated: only act on transitions into connected state.
        ObservationToken.observe({
            NostrRelayManager.shared.isConnected
        }, emitInitial: true) { connected in
            if connected {
                GatewayService.shared.flushQueuedUplinks()
                BridgeService.shared.ensureSubscriptionOpen()
                BridgeService.shared.flushQueuedUplinks()
                BridgeService.shared.publishPresence()
            }
        }
        .store(in: &viewModel.observations)

        NotificationCenter.default.publisher(for: .geoRelayDirectoryDidRefresh)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated {
                    BridgeService.shared.handleRelayDirectoryRefresh()
                    GatewayService.shared.flushQueuedUplinks()
                }
            }
            .store(in: &viewModel.cancellables)

        // Own feed events that only a mesh gateway took while the network
        // gate was closed go to the relay queue as soon as the gate opens.
        ObservationToken.observe({
            NetworkActivationService.shared.activationAllowed
        }, emitInitial: true) { allowed in
            if allowed {
                GatewayService.shared.publishHeldOwnUplinks()
            }
        }
        .store(in: &viewModel.observations)

        // Apply the persisted toggle at launch.
        if gateway.isEnabled {
            bleService.setLocalCapability(.gateway, enabled: true)
        }
    }

    /// Wires the mesh-bridge policy layer (`BridgeService`) to the mesh
    /// transport, the relay manager, location, and the public timeline. Same
    /// closure-injection style as `configureGateway`.
    func configureBridge() {
        guard let viewModel, let bleService = viewModel.meshService as? MeshBridgingTransport else { return }
        configureBridge(bleService: bleService)
    }
}

extension ChatViewModelBootstrapper {
    func configureBridge(
        bleService: MeshBridgingTransport,
        bridge: BridgeService = .shared,
        gateway: GatewayService = .shared,
        relayManager: NostrRelayManager = .shared,
        closestRelays: @escaping @MainActor (String, Int) -> [String] = { GeoRelayDirectory.shared.closestRelays(toGeohash: $0, count: $1) },
        notificationCenter: NotificationCenter = .default,
        activationAllowedPublisher: AnyPublisher<Bool, Never>? = nil
    ) {
        guard let viewModel else { return }
        let idBridge = viewModel.idBridge

        bridge.publishToRelays = { event, cell, fromOwnLocation in
            let isPresence = event.kind == NostrProtocol.EventKind.geohashPresence.rawValue
            Self.publishToGeoRelays(
                event: event,
                geohash: cell,
                logPrefix: "🌉 Bridge",
                queueIfDisconnected: !isPresence,
                requiresLocationAuthorization: fromOwnLocation,
                closestRelays: closestRelays,
                relayManager: relayManager
            )
        }
        bridge.openSubscription = { [weak bridge] cells in
            Self.subscribeBridgeRendezvous(
                cells: cells,
                closestRelays: closestRelays,
                relayManager: relayManager
            ) { event in
                bridge?.handleRendezvousEvent(event, signatureAlreadyVerified: true)
            }
        }
        bridge.closeSubscription = {
            relayManager.unsubscribe(id: Self.bridgeSubscriptionID)
        }
        bridge.isSubscriptionRegistered = {
            relayManager.hasRegisteredSubscription(id: Self.bridgeSubscriptionID)
        }
        bridge.relaysConnected = { relayManager.isConnected }
        bridge.locationCell = { [weak viewModel] in
            guard let location = viewModel?.locationManager else { return nil }
            return BridgeService.ownLocationCell(
                from: location.availableChannels,
                permission: location.permissionState
            )
        }
        bridge.requestLocationFix = { [weak viewModel] in
            viewModel?.locationManager.refreshChannels()
        }
        bridge.meshAdvertisedCell = { [weak bleService] in
            bleService?.advertisedBridgeGeohash()
        }
        bridge.sendToBridgePeer = { [weak bleService] payload, peer in
            bleService?.sendNostrCarrier(payload, to: peer) ?? false
        }
        bridge.availableBridgePeers = { [weak bleService] in
            bleService?.reachableBridgePeers() ?? []
        }
        bridge.broadcastToMesh = { [weak bleService] payload in
            bleService?.broadcastNostrCarrier(payload)
        }
        bridge.injectInbound = { [weak viewModel] inbound in
            viewModel?.handlePublicMessage(BitchatMessage(
                id: inbound.messageID,
                sender: inbound.senderNickname,
                content: inbound.content,
                timestamp: inbound.timestamp,
                isRelay: false,
                senderPeerID: PeerID(bridge: inbound.senderPubkey),
                isBridged: true
            ))
        }
        bridge.removeInjectedInbound = { [weak viewModel] messageID in
            viewModel?.removeBridgeInjectedPublicMessage(withID: messageID)
        }
        bridge.isInjectedInboundPresent = { [weak viewModel] messageID in
            viewModel?.bridgeInjectedPublicMessageIsPresent(withID: messageID) ?? false
        }
        bridge.isMessageSeenLocally = { [weak viewModel] messageID in
            viewModel?.publicConversationContainsMessage(withID: messageID, in: .mesh) ?? false
        }
        bridge.deriveIdentity = { cell in
            try idBridge.deriveIdentity(forBridgeRendezvous: cell)
        }
        bridge.myNickname = { [weak viewModel] in viewModel?.nickname ?? "" }

        // The `.bridge` capability + cell TLV advertise serving duty: "send
        // me deposits, and this is the island's cell". One switch: bridging
        // with a known cell is serving (deposits queue through connectivity
        // gaps, so the advertisement doesn't flap with the relays).
        let updateAdvertisement: @MainActor () -> Void = { [weak bleService, weak bridge] in
            guard let bridge else { return }
            let advertise = bridge.isEnabled && bridge.activeCell != nil
            bleService?.setLocalBridgeGeohash(advertise ? bridge.activeCell : nil)
            bleService?.setLocalCapability(.bridge, enabled: advertise)
        }
        bridge.onEnabledChanged = { [weak viewModel] enabled in
            updateAdvertisement()
            // One switch collapses further: the bridge toggle also drives
            // the geohash-channel gateway — bridging with internet means
            // sharing it with the mesh around you, full stop.
            gateway.setEnabled(enabled)
            // Flipping the switch is the user-initiated moment to ask for
            // location if it was never asked; otherwise the bridge sits
            // cell-less with only a settings caption explaining why.
            if enabled, viewModel?.locationManager.permissionState == .notDetermined {
                viewModel?.locationManager.enableLocationChannels()
            }
        }
        bridge.onActiveCellChanged = { _ in updateAdvertisement() }
        // Align a persisted split state (e.g. gateway enabled back when it
        // had its own toggle) to the single switch at launch.
        if gateway.isEnabled != bridge.isEnabled {
            gateway.setEnabled(bridge.isEnabled)
        }

        // Location fixes (or losing them) move the rendezvous cell.
        ObservationToken.observe { [weak viewModel] in
            _ = viewModel?.locationManager.availableChannels
        } onChange: { [weak bridge] in
            bridge?.refreshRendezvous()
        }
        .store(in: &viewModel.observations)
        // The authorization callback lands asynchronously after launch; the
        // bootstrap-time location request races it and silently no-ops, so
        // re-enter when the permission state resolves (field bug: bridge
        // stayed cell-less for a whole session).
        ObservationToken.observe({ [weak viewModel] in
            viewModel?.locationManager.permissionState
        }) { [weak bridge] _ in
            bridge?.refreshRendezvous()
        }
        .store(in: &viewModel.observations)

        // Retry bridge rendezvous once the geo relay directory loads or refreshes
        // or when the network activation gate opens.
        let directoryUpdates = notificationCenter.publisher(for: .geoRelayDirectoryDidRefresh).map { _ in () }
        let activationOpened = (activationAllowedPublisher ?? ObservationToken.publisher { NetworkActivationService.shared.activationAllowed })
            .removeDuplicates()
            .filter { $0 }
            .map { _ in () }
        directoryUpdates
            .merge(with: activationOpened)
            .receive(on: DispatchQueue.main)
            .sink { [weak viewModel, weak bridge, weak relayManager] _ in
                guard let viewModel,
                      viewModel.networkActivationAllowed,
                      let relayManager,
                      relayManager.isNetworkActivationAllowed,
                      let bridge,
                      bridge.isEnabled else { return }
                bridge.ensureSubscriptionOpen()
            }
            .store(in: &viewModel.cancellables)

        // Apply the persisted toggle at launch.
        if bridge.isEnabled {
            bridge.refreshRendezvous()
            updateAdvertisement()
        }
    }
}

private extension ChatViewModelBootstrapper {

    /// Wires courier-over-bridge (`BridgeCourierService`) to the relay
    /// manager, the mesh transport's sealing/opening primitives, the courier
    /// store, and the message router's deposit path.
    func configureBridgeCourier() {
        guard let viewModel, let bleService = viewModel.meshService as? MeshBridgingTransport else { return }
        let courier = BridgeCourierService.shared

        courier.bridgeEnabled = { [weak viewModel] in
            guard let viewModel else { return false }
            return BridgeService.shared.isEnabled
                && viewModel.networkActivationAllowed
                && viewModel.isNostrActivationAllowed()
        }
        // A geo/custom relay does not make a global courier drop durable.
        // Require an actually connected default (DM) relay and allowed Nostr
        // activation so `sendEvent` writes to at least one intended relay
        // instead of leaking traffic while Nostr or panic recovery is gated.
        courier.relaysConnected = { [weak viewModel] in
            viewModel?.isNostrDMRelayConnected() ?? false
        }
        courier.publishEvent = { event, completion in
            // Default (DM) relays: drops need the standing global relay set,
            // not geo relays — sender and recipient share no cell.
            // This confirmed path never falls back to the volatile relay
            // queue; bridge dedup is committed only after NIP-20 OK.
            NostrRelayManager.shared.sendEventImmediately(event, completion: completion)
        }
        courier.openSubscription = { tagsHex in
            NostrRelayManager.shared.unsubscribe(id: Self.courierDropSubscriptionID)
            NostrRelayManager.shared.subscribe(
                filter: .courierDrops(
                    recipientTagsHex: tagsHex,
                    since: Date().addingTimeInterval(-CourierEnvelope.maxLifetimeSeconds)
                ),
                id: Self.courierDropSubscriptionID,
                handler: { event in
                    BridgeCourierService.shared.handleDropEvent(event)
                }
            )
        }
        courier.closeSubscription = {
            NostrRelayManager.shared.unsubscribe(id: Self.courierDropSubscriptionID)
        }
        let transport = viewModel.meshService
        courier.myNoiseKey = { [weak transport] in
            transport?.noiseStaticPublicKeyData()
        }
        courier.localVerifiedPeers = { [weak bleService] in
            bleService?.verifiedPeersWithNoiseKeys() ?? []
        }
        courier.sealEnvelope = { [weak bleService] content, messageID, recipientKey in
            bleService?.sealBridgeCourierEnvelope(content, messageID: messageID, recipientNoiseKey: recipientKey)
        }
        courier.openEnvelope = { [weak bleService] envelope in
            bleService?.openBridgedCourierEnvelope(envelope) ?? false
        }
        courier.deliverToPeer = { [weak bleService] envelope, peerID in
            bleService?.deliverBridgedEnvelope(envelope, to: peerID) ?? false
        }
        courier.heldEnvelopes = { cooldown in
            CourierStore.shared.envelopesForBridgePublish(cooldown: cooldown)
        }
        courier.markHeldEnvelopePublished = { envelope in
            CourierStore.shared.markBridgePublished(envelope)
        }

        viewModel.messageRouter.bridgeCourierDeposit = { content, messageID, recipientKey, completion in
            BridgeCourierService.shared.depositDrop(
                content: content,
                messageID: messageID,
                recipientNoiseKey: recipientKey,
                completion: completion
            )
        }
        // The completion flows back only after a default relay accepts the
        // event, so a rejected or unacknowledged write never becomes sent.
        viewModel.messageRouter.startBridgeDepositSweep()
        bleService.onVerifiedPeerAnnounce = { _ in
            Task { @MainActor in
                BridgeCourierService.shared.refreshAfterVerifiedAnnounce()
            }
        }
        ObservationToken.observe({
            NetworkActivationService.shared.activationAllowed
        }) { _ in
            BridgeCourierService.shared.refresh()
        }
        .store(in: &viewModel.observations)

        // Relay connectivity gates everything; refresh (re)opens or closes.
        // Deduped: refresh() resubscribes on state transitions only.
        ObservationToken.observe({
            NostrRelayManager.shared.isDMRelayConnected
        }, emitInitial: true) { [weak viewModel] connected in
            BridgeCourierService.shared.refresh()
            guard connected, let viewModel else { return }
            Self.flushNostrConnectivityRecovery(for: viewModel, includeRouterOutbox: false)
        }
        .store(in: &viewModel.observations)

        // Retry deferred GeoDM/Nostr read receipts and queued hybrid group /
        // GeoDM Nostr deliveries when network activation returns, and allow
        // physical BLE courier fallback immediately when the device goes offline.
        ObservationToken.observe({
            NetworkActivationService.shared.activationAllowed
        }, emitInitial: true) { [weak viewModel] allowed in
            guard let viewModel else { return }
            if allowed {
                Self.flushNostrConnectivityRecovery(for: viewModel, includeRouterOutbox: false)
            } else {
                viewModel.messageRouter.retryBridgeCourierDeposits()
            }
        }
        .store(in: &viewModel.observations)
        // Toggle changes re-evaluate the watch set.
        ObservationToken.observe({
            BridgeService.shared.isEnabled
        }) { _ in
            BridgeCourierService.shared.refresh()
        }
        .store(in: &viewModel.observations)

        courier.refresh()
    }

    /// Wires the Tri-Band Radio Fabric (`UWBRangingService`, `WiFiBulkTransferService`,
    /// and `LoRaBridgeService`) onto the mesh transport's Noise control plane,
    /// capability announces, private media delivery, and LoRa packet injection.
    func configureTriBandRadio() {
        guard let viewModel, let triBandTransport = viewModel.meshService as? MeshTriBandTransporting else { return }
        TriBandRadioCoordinator.shared.configure(
            transport: triBandTransport,
            localFingerprint: { [weak viewModel] in
                viewModel?.meshService.noiseIdentityFingerprint()
            },
            isPeerBlocked: { [weak viewModel] peerID in
                viewModel?.isPeerBlocked(peerID) ?? false
            },
            isPeerAuthorizedForCrewRanging: { [weak viewModel] peerID, groupID in
                guard let viewModel,
                      let fp = viewModel.getFingerprint(for: peerID),
                      let group = viewModel.groupStore.group(withID: groupID),
                      group.crewModeEnabled else {
                    return false
                }
                return group.members.contains { $0.fingerprint == fp }
            },
            isPeerAuthorizedForWiFiBulk: { [weak viewModel] peerID in
                guard let viewModel else { return false }
                if let fp = viewModel.getFingerprint(for: peerID),
                   viewModel.peerIdentityStore.isVerified(fp) {
                    return true
                }
                let noiseKey = peerID.noiseKey ?? viewModel.noisePublicKey(for: peerID)
                let status = noiseKey.flatMap { viewModel.favoriteRelationship(forNoiseKey: $0) }
                    ?? viewModel.favoriteRelationship(forPeerID: peerID)
                if status?.isMutual == true {
                    return true
                }
                return false
            },
            hasEstablishedNoiseSession: { [weak viewModel] peerID in
                viewModel?.hasEstablishedNoiseSession(with: peerID) ?? false
            },
            peerFingerprint: { [weak viewModel] peerID in
                viewModel?.noiseSessionPublicKeyData(for: peerID.toShort())?.sha256Fingerprint()
            },
            onPeerVerifiedByUWB: { [weak viewModel] peerID, confirmedFingerprint in
                viewModel?.verificationCoordinator.verifyAuthenticatedFingerprint(
                    confirmedFingerprint,
                    for: peerID
                ) ?? false
            },
            onBlockedOutboundTransferCancelled: { [weak viewModel] transferID in
                viewModel?.failBlockedWiFiMediaTransfers([transferID])
            }
        )
    }

    @MainActor
    private static func flushNostrConnectivityRecovery(
        for viewModel: ChatViewModel,
        includeRouterOutbox: Bool
    ) {
        if viewModel.networkActivationAllowed {
            viewModel.ensureNostrMessageHandlingSubscribed()
        }
        if includeRouterOutbox {
            viewModel.messageRouter.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            viewModel.messageRouter.retryBridgeCourierDeposits()
        }
        viewModel.groupCoordinator.flushPendingNostrDeliveries()
        viewModel.privateConversationCoordinator.flushPendingGeohashDMs()
        if viewModel.networkActivationAllowed,
           viewModel.isAppActive,
           let selectedPeer = viewModel.selectedPrivateChatPeer {
            viewModel.markPrivateMessagesAsRead(from: selectedPeer)
        }
    }

    private static let bridgeSubscriptionID = "bridge-rendezvous"
    private static let courierDropSubscriptionID = "bridge-courier-drops"

    func bindTeleportState() {
        guard let viewModel else { return }
        let syncTeleportState: @MainActor (Bool) -> Void = { [weak viewModel] isTeleported in
            guard let viewModel else { return }
            Task { @MainActor [weak viewModel] in
                guard let viewModel,
                      case .location(let channel) = viewModel.activeChannel,
                      let identity = try? viewModel.idBridge.deriveIdentity(forGeohash: channel.geohash)
                else {
                    return
                }

                let key = identity.publicKeyHex.lowercased()
                let inRegional = viewModel.locationManager.availableChannels.contains {
                    $0.geohash == channel.geohash
                }

                if isTeleported && !inRegional {
                    viewModel.locationPresenceStore.markTeleported(key)
                } else {
                    viewModel.locationPresenceStore.clearTeleported(key)
                }
            }
        }
        ObservationToken.observe { [weak viewModel] in
            guard let viewModel else { return }
            _ = viewModel.locationManager.teleported
            _ = viewModel.locationManager.selectedChannel
            _ = viewModel.locationManager.availableChannels
        } onChange: { [weak viewModel] in
            guard let viewModel else { return }
            syncTeleportState(viewModel.locationManager.teleported)
        }
        .store(in: &viewModel.observations)
        DispatchQueue.main.async { [weak viewModel] in
            MainActor.assumeIsolated {
                guard let viewModel else { return }
                syncTeleportState(viewModel.locationManager.teleported)
            }
        }
    }

    func registerObservers() {
        guard let viewModel else { return }
        NotificationCenter.default.addObserver(
            viewModel,
            selector: #selector(ChatViewModel.handleFavoriteStatusChanged(_:)),
            name: .favoriteStatusChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            viewModel,
            selector: #selector(ChatViewModel.handlePeerStatusUpdate(_:)),
            name: .peerStatusUpdated,
            object: nil
        )
    }
}

@MainActor
extension ChatViewModelBootstrapper {
    static func subscribeBridgeRendezvous(
        cells: [String],
        closestRelays: (String, Int) -> [String] = { GeoRelayDirectory.shared.closestRelays(toGeohash: $0, count: $1) },
        relayManager: NostrRelayManager = .shared,
        onEvent: @escaping (NostrEvent) -> Void
    ) {
        guard let cell = cells.first else { return }
        let relays = closestRelays(cell, TransportConfig.nostrGeoRelayCount)
        // Refuse rather than fall back to default DM relays with the user's geographic cell.
        guard !relays.isEmpty else {
            SecureLogger.warning("🌉 Bridge: no geo relays for cell \(cell); skipping rendezvous subscription", category: .courier)
            relayManager.unsubscribe(id: Self.bridgeSubscriptionID)
            return
        }
        relayManager.subscribe(
            filter: .bridgeRendezvous(cells, since: Date().addingTimeInterval(-BridgeService.Limits.maxEventAgeSeconds)),
            id: Self.bridgeSubscriptionID,
            relayUrls: relays,
            handler: onEvent
        )
    }
}
