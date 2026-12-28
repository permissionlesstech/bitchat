//
// ChatViewModelBootstrapper+BridgeAndRadio.swift
// bitchat
//

import BitFoundation
import BitLogger
import Combine
import Foundation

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
            guard let bridge else { return }
            Self.subscribeBridgeRendezvous(
                cells: cells,
                closestRelays: closestRelays,
                relayManager: relayManager,
                bridge: bridge
            )
        }
        bridge.closeSubscription = {
            relayManager.unsubscribe(id: Self.bridgeSubscriptionID)
        }
        bridge.isSubscriptionRegistered = {
            relayManager.hasRegisteredSubscription(id: Self.bridgeSubscriptionID)
        }
        bridge.isSubscriptionConnected = {
            relayManager.isSubscriptionConnected(id: Self.bridgeSubscriptionID)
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

extension ChatViewModelBootstrapper {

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
    static func flushNostrConnectivityRecovery(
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
        Self.subscribeFavoriteStatusChanges(for: viewModel)
            .store(in: &viewModel.cancellables)
        Self.subscribePeerStatusUpdates(for: viewModel)
            .store(in: &viewModel.cancellables)
    }

    private nonisolated static func subscribeFavoriteStatusChanges(
        for viewModel: ChatViewModel
    ) -> AnyCancellable {
        NotificationCenter.default.publisher(for: .favoriteStatusChanged)
            .sink { [weak viewModel] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        viewModel?.handleFavoriteStatusChanged()
                    }
                } else {
                    Task { @MainActor [weak viewModel] in
                        viewModel?.handleFavoriteStatusChanged()
                    }
                }
            }
    }

    private nonisolated static func subscribePeerStatusUpdates(
        for viewModel: ChatViewModel
    ) -> AnyCancellable {
        NotificationCenter.default.publisher(for: .peerStatusUpdated)
            .sink { [weak viewModel] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        viewModel?.handlePeerStatusUpdate()
                    }
                } else {
                    Task { @MainActor [weak viewModel] in
                        viewModel?.handlePeerStatusUpdate()
                    }
                }
            }
    }
}

@MainActor
extension ChatViewModelBootstrapper {
    /// Opens the bridge's rendezvous subscription. Its sockets are not open
    /// yet when this returns, so the first heartbeat goes out on EOSE.
    static func subscribeBridgeRendezvous(
        cells: [String],
        closestRelays: (String, Int) -> [String] = { GeoRelayDirectory.shared.closestRelays(toGeohash: $0, count: $1) },
        relayManager: NostrRelayManager = .shared,
        bridge: BridgeService
    ) {
        subscribeBridgeRendezvous(
            cells: cells,
            closestRelays: closestRelays,
            relayManager: relayManager,
            onEvent: { [weak bridge] event in
                bridge?.handleRendezvousEvent(event, signatureAlreadyVerified: true)
            },
            onEOSE: { [weak bridge] in
                bridge?.publishPresence()
            }
        )
    }

    static func subscribeBridgeRendezvous(
        cells: [String],
        closestRelays: (String, Int) -> [String] = { GeoRelayDirectory.shared.closestRelays(toGeohash: $0, count: $1) },
        relayManager: NostrRelayManager = .shared,
        onEvent: @escaping (NostrEvent) -> Void,
        onEOSE: (() -> Void)? = nil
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
            allowsEOSEGrace: true,
            handler: onEvent,
            onEOSE: onEOSE
        )
    }
}
