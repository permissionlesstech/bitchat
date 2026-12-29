//
// ChatViewModelBootstrapperTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CoreLocation
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

@MainActor
struct ChatViewModelBootstrapperTests {

    /// Nicknames name the authors of messages on screen, including replayed
    /// history from people no longer present. Roster publishes prune presence
    /// state (teleport markers) but must keep those names resolvable for
    /// /msg, /block, autocomplete and DM headers.
    @Test func rosterPublishesKeepNicknamesOfAuthorsWhoAreNotPresent() async {
        let viewModel = makeViewModel()
        // The initial (mesh) channel arrives asynchronously and resets the
        // tracker; let startup settle first.
        await drainMainQueue()

        let geohash = "u4pruyd"
        viewModel.currentGeohash = geohash
        viewModel.participantTracker.setActiveGeohash(geohash)
        let author = String(repeating: "a", count: 64)
        // A replayed message from ten minutes ago: named, but not present.
        viewModel.setGeoNickname("troll", forPubkey: author)
        viewModel.participantTracker.recordParticipant(pubkeyHex: author, seenAt: Date().addingTimeInterval(-600))

        // Someone else arrives, so the roster publishes and the prune runs.
        let newcomer = String(repeating: "b", count: 64)
        viewModel.participantTracker.recordParticipant(pubkeyHex: newcomer)
        await viewModel.participantTracker.pendingRefreshTask?.value
        #expect(viewModel.participantTracker.visiblePeople.map(\.id) == [newcomer])

        #expect(viewModel.geoNicknames[author] == "troll")
    }

    /// Teleport markers follow the roster, which prunes them only as it
    /// changes. A teleport tag replayed from before the activity window must
    /// not mark its absent author: the marker would wait for them, and when
    /// they came back, no longer teleported, they'd still be badged.
    @Test func expiredReplayedTeleportTagDoesNotFollowItsAuthorBackIn() async throws {
        let viewModel = makeViewModel()
        await drainMainQueue()

        let geohash = "u4pruyd"
        viewModel.currentGeohash = geohash
        viewModel.participantTracker.setActiveGeohash(geohash)
        let sender = try NostrIdentity.generate()
        // Replayed on join: a message they sent teleported, ten minutes ago.
        let replayed = try NostrEvent(
            pubkey: sender.publicKeyHex,
            createdAt: Date().addingTimeInterval(-600),
            kind: .ephemeralEvent,
            tags: [["g", geohash], ["t", "teleport"]],
            content: "from earlier"
        ).sign(with: sender.schnorrSigningKey())
        viewModel.nostrCoordinator.inbound.handleNostrEvent(replayed, isHistoryReplay: true)
        await drainMainQueue()

        // They come back, live and local.
        let live = try NostrProtocol.createEphemeralGeohashEvent(
            content: "back",
            geohash: geohash,
            senderIdentity: sender
        )
        viewModel.nostrCoordinator.inbound.handleNostrEvent(live)
        await viewModel.participantTracker.pendingRefreshTask?.value

        let key = sender.publicKeyHex.lowercased()
        #expect(viewModel.participantTracker.visiblePeople.map(\.id) == [key])
        #expect(!viewModel.teleportedGeo.contains(key))
    }

    @Test func teleportedChannelKeepsSelfTeleportBadgeWhenAvailableChannelsAreEmpty() async throws {
        let viewModel = makeViewModel()
        await drainMainQueue()

        let geohash = "u4pru"
        let channel = GeohashChannel(level: .city, geohash: geohash)
        let selfKey = try viewModel.idBridge.deriveIdentity(forGeohash: geohash).publicKeyHex.lowercased()

        #expect(viewModel.locationManager.availableChannels.isEmpty)
        viewModel.locationManager.markTeleported(for: geohash, true)
        viewModel.locationManager.select(.location(channel))
        await drainMainQueue()

        await viewModel.participantTracker.pendingRefreshTask?.value
        #expect(viewModel.locationManager.teleported)
        #expect(viewModel.teleportedGeo.contains(selfKey))
    }

    @Test func switchingChannelsPrunesOnlyDepartedTeleportBadges() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let tracker = viewModel.participantTracker
        let departing = String(repeating: "a", count: 64)
        let arriving = String(repeating: "b", count: 64)
        tracker.setActiveGeohash("u4pru")
        tracker.recordParticipant(pubkeyHex: departing)
        viewModel.nostrCoordinator.presence.markPeerTeleported(departing)
        await tracker.pendingRefreshTask?.value
        #expect(viewModel.teleportedGeo == [departing])

        tracker.setActiveGeohash(nil)
        #expect(viewModel.teleportedGeo.isEmpty)
        tracker.setActiveGeohash("9q8yy")
        tracker.recordParticipant(pubkeyHex: arriving)
        viewModel.nostrCoordinator.presence.markPeerTeleported(arriving)
        await tracker.pendingRefreshTask?.value
        #expect(viewModel.teleportedGeo == [arriving])

        tracker.removeParticipant(pubkeyHex: arriving)
        #expect(viewModel.teleportedGeo.isEmpty)
    }

    @Test func switchingBeforeFirstRosterPublicationRetiresIncomingBadge() async throws {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let tracker = viewModel.participantTracker
        let geohash = "u4pru"
        viewModel.currentGeohash = geohash
        tracker.setActiveGeohash(geohash)
        let sender = try NostrIdentity.generate()
        let arrival = try NostrProtocol.createEphemeralGeohashEvent(
            content: "",
            geohash: geohash,
            senderIdentity: sender,
            teleported: true
        )
        viewModel.nostrCoordinator.inbound.handleNostrEvent(arrival)
        let batch = try #require(tracker.pendingRefreshTask)
        #expect(viewModel.teleportedGeo == [sender.publicKeyHex.lowercased()])
        tracker.setActiveGeohash(nil)
        await batch.value
        #expect(batch.isCancelled)
        #expect(viewModel.teleportedGeo.isEmpty)
        #expect(tracker.visiblePeople.isEmpty)
    }

    @Test func nostrBlockedContactSuppressesBLEFavoriteControlsAndPrunesQueuedTogglesImmediately() async throws {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let ble = MockTransport()
        let locationSuite = "ChatViewModelBootstrapperTests.block.\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: locationSuite))
        storage.removePersistentDomain(forName: locationSuite)
        defer { storage.removePersistentDomain(forName: locationSuite) }

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: ble,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            panicMediaWipe: {}
        )
        await drainMainQueue()

        let peerNostr = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0x7E, count: 32)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let fullPeerID = PeerID(hexData: noiseKey)

        viewModel.nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey,
            nostrPubkey: peerNostr.publicKeyHex,
            nickname: "RoutePeer"
        )
        viewModel.syncDirectNostrRoutes()

        // 1. Queue [FAVORITED] while offline under shortPeerID, then Nostr-block and
        //    immediately unblock synchronously: the block observer must eagerly prune
        //    the pre-block queued notification so it cannot resurrect on BLE connect.
        viewModel.messageRouter.sendFavoriteNotification(to: shortPeerID, isFavorite: true)
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: true)
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: false)

        ble.connectedPeers.insert(shortPeerID)
        viewModel.messageRouter.flushOutbox(for: shortPeerID)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // 2. Re-block the Nostr pubkey (which strips the supplemental route from
        //    NostrTransport so liveNpub resolves to nil) while BLE is connected:
        //    direct BLE favorite notifications must still be suppressed for both
        //    shortPeerID and fullPeerID.
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: true)
        viewModel.syncDirectNostrRoutes()
        #expect(viewModel.messageRouter.nostrTransport?.favoriteNotificationNpub(for: shortPeerID) == nil)

        viewModel.messageRouter.sendFavoriteNotification(to: shortPeerID, isFavorite: true)
        viewModel.messageRouter.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        viewModel.messageRouter.flushOutbox(for: shortPeerID)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // 3. A BLE peer whose Nostr key is known ONLY through a cryptographically
        //    verified group SignedNostrBinding (no nostrPeerRouteStore or favorite
        //    npub) must still be suppressed on BLE after syncDirectNostrRoutes()
        //    strips the live supplemental route, while an unverified group member
        //    routing hint must NOT be able to falsely block an honest peer.
        let groupPeerNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let groupPeerSign = Curve25519.Signing.PrivateKey()
        let groupPeerFP = groupPeerNoise.sha256Fingerprint()
        let groupPeerShortID = PeerID(publicKey: groupPeerNoise)
        let groupPeerFullID = PeerID(hexData: groupPeerNoise)
        let groupPeerNostr = try NostrIdentity.generate()

        let honestNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let honestSign = Curve25519.Signing.PrivateKey()
        let honestFP = honestNoise.sha256Fingerprint()
        let honestShortID = PeerID(publicKey: honestNoise)
        let framedBlockedNostr = try NostrIdentity.generate()

        for (fp, nk, sk, name) in [
            (groupPeerFP, groupPeerNoise, groupPeerSign.publicKey.rawRepresentation, "GroupPeer"),
            (honestFP, honestNoise, honestSign.publicKey.rawRepresentation, "HonestPeer")
        ] {
            identityManager.upsertCryptographicIdentity(
                fingerprint: fp,
                noisePublicKey: nk,
                signingPublicKey: sk,
                claimedNickname: name
            )
        }

        let groupID = Data((0..<16).map(UInt8.init))
        let groupKey = Data(repeating: 0x5A, count: 32)
        let group = BitchatGroup(
            groupID: groupID,
            name: "shared-group",
            epoch: 1,
            members: [
                GroupMember(
                    fingerprint: ble.noiseIdentityFingerprint(),
                    signingKey: ble.noiseSigningPublicKeyData(),
                    nickname: "Me"
                ),
                GroupMember(
                    fingerprint: groupPeerFP,
                    signingKey: groupPeerSign.publicKey.rawRepresentation,
                    nickname: "GroupPeer"
                ),
                GroupMember(
                    fingerprint: honestFP,
                    signingKey: honestSign.publicKey.rawRepresentation,
                    nickname: "HonestPeer",
                    nostrPubkeyHex: framedBlockedNostr.publicKeyHex
                )
            ],
            creatorFingerprint: ble.noiseIdentityFingerprint()
        )
        #expect(viewModel.groupStore.upsert(group, key: groupKey))

        let binding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: groupPeerSign.publicKey.rawRepresentation,
            nostrIdentity: groupPeerNostr,
            signWithEd25519: { try? groupPeerSign.signature(for: $0) }
        ))
        let sealedGroupMsg = try GroupCrypto.sealMessage(
            content: "prove binding",
            messageID: "group-bind-1",
            senderNickname: "GroupPeer",
            senderSigningKey: groupPeerSign.publicKey.rawRepresentation,
            senderNostrBinding: binding,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: groupID,
            epoch: 1,
            key: groupKey,
            sign: { try? groupPeerSign.signature(for: $0) }
        )
        viewModel.groupCoordinator.handleGroupMessagePayload(sealedGroupMsg, timestamp: Date())
        #expect(viewModel.computedDirectNostrRoutes()[groupPeerShortID] == groupPeerNostr.publicKeyHex.lowercased())

        ble.connectedPeers.formUnion([groupPeerShortID, honestShortID])
        let snapshots = [
            TransportPeerSnapshot(
                peerID: groupPeerShortID,
                nickname: "GroupPeer",
                isConnected: true,
                noisePublicKey: groupPeerNoise,
                lastSeen: Date()
            ),
            TransportPeerSnapshot(
                peerID: honestShortID,
                nickname: "HonestPeer",
                isConnected: true,
                noisePublicKey: honestNoise,
                lastSeen: Date()
            )
        ]
        ble.updatePeerSnapshots(snapshots)
        viewModel.unifiedPeerService.didUpdatePeerSnapshots(snapshots)

        identityManager.setNostrBlocked(groupPeerNostr.publicKeyHex, isBlocked: true)
        identityManager.setNostrBlocked(framedBlockedNostr.publicKeyHex, isBlocked: true)
        #expect(viewModel.messageRouter.nostrTransport?.favoriteNotificationNpub(for: groupPeerShortID) == nil)

        #expect(!viewModel.unifiedPeerService.toggleFavorite(groupPeerShortID))
        viewModel.messageRouter.sendFavoriteNotification(to: groupPeerShortID, isFavorite: true)
        viewModel.messageRouter.sendFavoriteNotification(to: groupPeerFullID, isFavorite: false)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // Unverified group memberRouting hint cannot frame HonestPeer as blocked.
        viewModel.messageRouter.sendFavoriteNotification(to: honestShortID, isFavorite: true)
        #expect(ble.sentFavoriteNotifications.map(\.peerID) == [honestShortID])
    }

    // MARK: - Bridge Rendezvous No-Default-DM-Relay Fallback

    @Test func bridgeRendezvousDoesNotFallBackToDefaultDMRelaysWhenGeoRelaysEmpty() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = try makeBridgeWiringHarness()
            defer { harness.cleanup() }

            harness.closestRelaysBox.withLock { $0 = [:] }
            harness.bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let cellResolved = await TestHelpers.waitUntil { harness.bridge.activeCell != nil }
            try #require(cellResolved)
            await drainMainQueue()

            let builtInURLs = NostrRelayManager.builtInRelayURLs
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.bridge.subscribedCells.isEmpty)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(harness.session.sentPayloads().isEmpty)

            // When GeoRelayDirectory loads and posts `.geoRelayDirectoryDidRefresh`,
            // bridge rendezvous opens strictly on the cell's geo relays.
            let cell = try #require(harness.bridge.activeCell)
            let geoRelay = "wss://geo-bridge-one.example"
            harness.closestRelaysBox.withLock { $0 = [cell: [geoRelay]] }
            harness.notificationCenter.post(name: .geoRelayDirectoryDidRefresh, object: nil)

            let subscribedOnRefresh = await TestHelpers.waitUntil {
                harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && !harness.session.sentPayloads(forURLs: [geoRelay], containing: "REQ").isEmpty
            }
            #expect(subscribedOnRefresh)
            #expect(harness.bridge.subscribedCells.count == 9)
            #expect(harness.bridge.subscribedCells.contains(cell))
            #expect(harness.stubBLE.advertisedCell == cell)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(Set(harness.session.requestedRelayURLs()).subtracting(builtInURLs) == [geoRelay])

            // Subsequent directory refreshes do not tear down or duplicate an active subscription.
            let reqCountBeforeSecondRefresh = harness.session.sentPayloads(containing: "REQ").count
            harness.notificationCenter.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(harness.session.sentPayloads(containing: "REQ").count == reqCountBeforeSecondRefresh)
        }
    }

    @Test func bridgeRendezvousClosesPreviousCellSubscriptionWhenNewCellHasNoGeoRelays() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = try makeBridgeWiringHarness()
            defer { harness.cleanup() }

            let geoRelayA = "wss://geo-cell-a.example"
            let cellA = Geohash.encode(latitude: 55.6761, longitude: 12.5683, precision: BridgeService.Limits.cellPrecision)
            let cellB = Geohash.encode(latitude: 37.7749, longitude: -122.4194, precision: BridgeService.Limits.cellPrecision)
            try #require(cellA != cellB)

            harness.closestRelaysBox.withLock { $0 = [cellA: [geoRelayA]] }
            harness.bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let openedA = await TestHelpers.waitUntil {
                harness.bridge.activeCell == cellA
                    && harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && harness.session.sentPayloads(containing: "\"REQ\"").count == 1
            }
            try #require(openedA)
            #expect(harness.bridge.subscribedCells.contains(cellA))

            // Moving to cell B without geo relays closes cell A and refuses default-relay fallback.
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 37.7749, longitude: -122.4194)]
            )

            let builtInURLs = NostrRelayManager.builtInRelayURLs
            let movedToB = await TestHelpers.waitUntil {
                harness.bridge.activeCell == cellB
                    && !harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && harness.session.sentPayloads(containing: "\"CLOSE\"").count == 1
            }
            #expect(movedToB)
            #expect(harness.bridge.subscribedCells.isEmpty)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(Set(harness.session.requestedRelayURLs()).subtracting(builtInURLs) == [geoRelayA])
        }
    }

    @Test func bridgeRendezvousRetryRespectsActivationStealthAndPanicWipe() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let center = NotificationCenter()
            let suite = "ChatViewModelBootstrapperTests.gates.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            let bridge = BridgeService(defaults: defaults, notificationCenter: center)
            let gateway = GatewayService(defaults: defaults)
            let activationAllowed = OSAllocatedUnfairLock(initialState: false)
            let activationSubject = PassthroughSubject<Bool, Never>()
            let harness = try makeBridgeWiringHarness(
                defaults: defaults,
                bridge: bridge,
                gateway: gateway,
                notificationCenter: center,
                activationAllowed: { activationAllowed.withLock { $0 } },
                activationAllowedPublisher: activationSubject.eraseToAnyPublisher()
            )
            defer { harness.cleanup() }

            let cell = Geohash.encode(latitude: 55.6761, longitude: 12.5683, precision: BridgeService.Limits.cellPrecision)
            let geoRelay = "wss://geo-gated.example"
            harness.closestRelaysBox.withLock { $0 = [cell: [geoRelay]] }
            bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let resolved = await TestHelpers.waitUntil { bridge.activeCell == cell }
            try #require(resolved)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(bridge.subscribedCells.isEmpty)

            // Directory refresh while network activation is closed must NOT subscribe.
            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.requestedRelayURLs().isEmpty)

            // Opening activation gate retries and subscribes strictly on geoRelay.
            activationAllowed.withLock { $0 = true }
            activationSubject.send(true)
            let openedOnActivation = await TestHelpers.waitUntil {
                harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && harness.session.requestedRelayURLs() == [geoRelay]
            }
            #expect(openedOnActivation)

            // Switching to Stealth disables bridge and keeps refreshes quiet.
            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
            await drainMainQueue()
            #expect(!bridge.isEnabled)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

            // Restoring Everyday enables bridge; panicRecoveryBlocked still gates retries while bridge is enabled.
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
            await drainMainQueue()
            #expect(bridge.isEnabled)

            harness.relayManager.unsubscribe(id: "bridge-rendezvous")
            let reqCountBeforeBlocked = harness.session.sentPayloads(containing: "REQ").count
            harness.viewModel.setPanicRecoveryBlocked(true)
            activationSubject.send(false)
            activationSubject.send(true)
            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.sentPayloads(containing: "REQ").count == reqCountBeforeBlocked)

            // Panic wipe + blocked recovery clear bridge and ignore fresh activation transitions and refreshes.
            bridge.resetForPanic()
            #expect(!bridge.isEnabled)
            #expect(bridge.activeCell == nil)
            #expect(harness.stubBLE.advertisedCell == nil)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            activationSubject.send(false)
            activationSubject.send(true)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.requestedRelayURLs() == [geoRelay])
            #expect(harness.session.sentPayloads(containing: "REQ").count == reqCountBeforeBlocked)
        }
    }

    @Test func bridgeRendezvousUsesLiveGeoRelayDirectoryAndRetriesAfterRefresh() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let directoryRelays = ["wss://geo-live-dir.example"]
            let mockEntry = GeoRelayDirectory.Entry(host: "geo-live-dir.example", lat: 55.6761, lon: 12.5683)
            let center = NotificationCenter()
            let dirSuite = "ChatViewModelBootstrapperTests.dir.\(UUID().uuidString)"
            let dirDefaults = try #require(UserDefaults(suiteName: dirSuite))
            dirDefaults.removePersistentDomain(forName: dirSuite)
            defer { dirDefaults.removePersistentDomain(forName: dirSuite) }

            let dirDeps = GeoRelayDirectoryDependencies(
                userDefaults: dirDefaults,
                notificationCenter: center,
                now: Date.init,
                remoteURL: URL(string: "https://example.com/relays.csv")!,
                fetchInterval: 3600,
                refreshCheckInterval: 3600,
                retryInitialSeconds: 60,
                retryMaxSeconds: 600,
                awaitTorReady: { true },
                makeFetchData: {
                    let csv = "Relay URL,Latitude,Longitude\ngeo-live-dir.example,\(mockEntry.lat),\(mockEntry.lon)\n"
                    return { _ in Data(csv.utf8) }
                },
                readData: { _ in nil },
                writeData: { _, _ in },
                cacheURL: { nil },
                bundledCSVURLs: { [] },
                currentDirectoryPath: { nil },
                retrySleep: { _ in },
                activeNotificationName: nil,
                autoStart: false,
                validationPolicy: GeoRelayDirectoryValidationPolicy(
                    maximumBytes: 64 * 1024,
                    maximumRows: 100,
                    maximumEntries: 100,
                    minimumRemoteEntries: 1,
                    minimumRetainedFraction: 0.0
                ),
                isNetworkActivationAllowed: { true }
            )
            let directory = GeoRelayDirectory(dependencies: dirDeps, asyncLocalLoad: false)
            #expect(directory.entries.isEmpty)

            let harness = try makeBridgeWiringHarness(
                notificationCenter: center,
                closestRelays: { geohash, count in directory.closestRelays(toGeohash: geohash, count: count) }
            )
            defer { harness.cleanup() }

            harness.bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let builtInURLs = NostrRelayManager.builtInRelayURLs
            let cellResolved = await TestHelpers.waitUntil { harness.bridge.activeCell != nil }
            try #require(cellResolved)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(harness.session.sentPayloads().isEmpty)

            directory.prefetchIfNeeded(force: true)

            let subscribedFromDirectory = await TestHelpers.waitUntil {
                harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && !harness.session.sentPayloads(forURLs: Set(directoryRelays), containing: "REQ").isEmpty
            }
            #expect(subscribedFromDirectory)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(Set(harness.session.requestedRelayURLs()).subtracting(builtInURLs) == Set(directoryRelays))
        }
    }

    @Test("markLocallyParticipated notifies @Observable observers without relying on groups self-assignment")
    func groupLocalParticipationNotifiesObserversWithoutMutatingGroupsArray() async {
        let viewModel = makeViewModel()
        let groupID = Data(repeating: 0x31, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x42, count: BitchatGroup.keyLength)
        let creator = GroupMember(
            fingerprint: String(repeating: "aa", count: 32),
            signingKey: Data(repeating: 0x11, count: 32),
            nickname: "creator"
        )
        let localMember = GroupMember(
            fingerprint: String(repeating: "bb", count: 32),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: "me"
        )
        let group = BitchatGroup(
            groupID: groupID,
            name: "Unsolicited Crew",
            epoch: 1,
            members: [creator, localMember],
            creatorFingerprint: creator.fingerprint
        )
        #expect(viewModel.groupStore.upsert(group, key: key, isUnsolicitedInvite: true))
        await drainMainQueue()
        #expect(!viewModel.groupStore.isLocallyParticipated(groupID: groupID))
        #expect(!viewModel.shouldActivateHybridNostr(forRoutes: [:]))

        var notifications = 0
        let token = ObservationToken.observe {
            _ = viewModel.groupStore.groups
            _ = viewModel.groupStore.locallyParticipatedGroupIDs
        } onChange: {
            notifications += 1
        }
        defer { token.cancel() }

        viewModel.groupStore.markLocallyParticipated(groupID: groupID)
        let notified = await TestHelpers.waitUntil { notifications == 1 }
        #expect(notified)
        #expect(viewModel.groupStore.isLocallyParticipated(groupID: groupID))
        #expect(viewModel.shouldActivateHybridNostr(forRoutes: [:]))
    }

    @Test("recordVerifiedMemberNostrPubkey notifies @Observable observers even when unverified member key already matches")
    func verifiedMemberBindingNotifiesObserversWhenGroupsArrayIsEqual() async {
        let viewModel = makeViewModel()
        let groupID = Data(repeating: 0x51, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x62, count: BitchatGroup.keyLength)
        let memberNostrHex = String(repeating: "cd", count: 32)
        let creator = GroupMember(
            fingerprint: String(repeating: "cc", count: 32),
            signingKey: Data(repeating: 0x33, count: 32),
            nickname: "creator"
        )
        let member = GroupMember(
            fingerprint: String(repeating: "dd", count: 32),
            signingKey: Data(repeating: 0x44, count: 32),
            nickname: "bob",
            nostrPubkeyHex: memberNostrHex
        )
        let group = BitchatGroup(
            groupID: groupID,
            name: "Verified Route Group",
            epoch: 1,
            members: [creator, member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(viewModel.groupStore.upsert(group, key: key))
        await drainMainQueue()
        #expect(viewModel.groupStore.verifiedMemberNostrPubkeyHex(inGroup: groupID, member: member) == nil)

        var notifications = 0
        let token = ObservationToken.observe {
            _ = viewModel.groupStore.groups
            _ = viewModel.groupStore.verifiedMemberBindingsByGroupID
        } onChange: {
            notifications += 1
        }
        defer { token.cancel() }

        #expect(
            viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: groupID,
                memberFingerprint: member.fingerprint,
                signingKey: member.signingKey,
                nostrPubkeyHex: memberNostrHex
            )
        )
        let notified = await TestHelpers.waitUntil { notifications == 1 }
        #expect(notified)
        #expect(viewModel.groupStore.verifiedMemberNostrPubkeyHex(inGroup: groupID, member: member) == memberNostrHex)
    }

    private struct BridgeWiringHarness {
        let viewModel: ChatViewModel
        let stubBLE: StubMeshBridgingTransport
        let bridge: BridgeService
        let gateway: GatewayService
        let relayManager: NostrRelayManager
        let locationManager: LocationChannelManager
        let session: RecordingBridgeRelaySession
        let notificationCenter: NotificationCenter
        let defaults: UserDefaults
        let defaultsSuite: String
        let closestRelaysBox: OSAllocatedUnfairLock<[String: [String]]>

        @MainActor
        func cleanup() {
            viewModel.cancellables.removeAll()
            viewModel.observations.removeAll()
            viewModel.endGeohashSampling()
            relayManager.resetForPanicWipe()
            bridge.resetForPanic()
            gateway.resetForPanic()
            defaults.removePersistentDomain(forName: defaultsSuite)
        }
    }

    private func makeBridgeWiringHarness(
        defaults existingDefaults: UserDefaults? = nil,
        bridge existingBridge: BridgeService? = nil,
        gateway existingGateway: GatewayService? = nil,
        notificationCenter: NotificationCenter = NotificationCenter(),
        activationAllowed: @escaping @Sendable () -> Bool = { true },
        activationAllowedPublisher: AnyPublisher<Bool, Never> = Empty<Bool, Never>().eraseToAnyPublisher(),
        closestRelays customClosestRelays: (@MainActor (String, Int) -> [String])? = nil
    ) throws -> BridgeWiringHarness {
        let suite = "ChatViewModelBootstrapperTests.bridge.\(UUID().uuidString)"
        let defaults = try existingDefaults ?? #require(UserDefaults(suiteName: suite))
        if existingDefaults == nil {
            defaults.removePersistentDomain(forName: suite)
        }

        let locationManager = LocationChannelManager(
            storage: defaults,
            locationManager: BootstrapperStubLocationManaging(authorizationStatus: .authorizedAlways),
            geocoder: BootstrapperStubGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let keychain = MockKeychain()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: locationManager,
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        viewModel.geoChannelCoordinator = nil
        viewModel.endGeohashSampling()

        let bootstrapper = ChatViewModelBootstrapper(viewModel: viewModel)
        let stubBLE = StubMeshBridgingTransport()
        let bridge = existingBridge ?? BridgeService(defaults: defaults, notificationCenter: notificationCenter)
        let gateway = existingGateway ?? GatewayService(defaults: defaults)
        let session = RecordingBridgeRelaySession()
        let relayManager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: activationAllowed,
                userTorEnabled: { false },
                hasMutualFavorites: { false },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: Just(Set<Data>()).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.authorized).eraseToAnyPublisher(),
                torEnforced: { false },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { session },
                scheduleAfter: { _, _ in },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] }
            )
        )
        viewModel.nostrRelayManager = relayManager

        let closestRelaysBox = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])
        let closestRelaysLookup = customClosestRelays ?? { geohash, count in
            Array((closestRelaysBox.withLock { $0[geohash] } ?? []).prefix(count))
        }
        bootstrapper.configureBridge(
            bleService: stubBLE,
            bridge: bridge,
            gateway: gateway,
            relayManager: relayManager,
            closestRelays: closestRelaysLookup,
            notificationCenter: notificationCenter,
            activationAllowedPublisher: activationAllowedPublisher
        )
        return BridgeWiringHarness(
            viewModel: viewModel,
            stubBLE: stubBLE,
            bridge: bridge,
            gateway: gateway,
            relayManager: relayManager,
            locationManager: locationManager,
            session: session,
            notificationCenter: notificationCenter,
            defaults: defaults,
            defaultsSuite: suite,
            closestRelaysBox: closestRelaysBox
        )
    }

    /// A private location manager: the shared one is switched by other
    /// suites running in parallel, and a switch clears nicknames and
    /// teleport markers.
    private func makeViewModel() -> ChatViewModel {
        let keychain = MockKeychain()
        let locationSuite = "ChatViewModelBootstrapperTests.\(UUID().uuidString)"
        let locationStorage = UserDefaults(suiteName: locationSuite) ?? .standard
        locationStorage.removePersistentDomain(forName: locationSuite)
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: locationStorage),
            userDefaults: locationStorage,
            panicMediaWipe: {}
        )
    }

    @MainActor
    private func drainMainQueue() async {
        for _ in 0..<4 {
            await TestHelpers.waitForMainQueueTurn()
        }
    }
}

private final class StubMeshBridgingTransport: MeshBridgingTransport {
    private(set) var advertisedCell: String?
    var onNostrCarrierPacket: (@MainActor (Data, PeerID, Bool) -> Void)?
    var onVerifiedPeerAnnounce: (@Sendable (PeerID) -> Void)?

    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {}
    func setLocalBridgeGeohash(_ cell: String?) { advertisedCell = cell }
    func advertisedBridgeGeohash() -> String? { nil }
    func reachableGatewayPeers() -> [PeerID] { [] }
    func reachableBridgePeers() -> [PeerID] { [] }
    func sendNostrCarrier(_ payload: Data, to gatewayPeer: PeerID) -> Bool { false }
    func broadcastNostrCarrier(_ payload: Data) {}
    func sealBridgeCourierEnvelope(_ content: String, messageID: String, recipientNoiseKey: Data) -> CourierEnvelope? { nil }
    func openBridgedCourierEnvelope(_ envelope: CourierEnvelope) -> Bool { false }
    func deliverBridgedEnvelope(_ envelope: CourierEnvelope, to peerID: PeerID) -> Bool { false }
    func verifiedPeersWithNoiseKeys() -> [(peerID: PeerID, noiseKey: Data)] { [] }
}

private final class RecordingBridgeRelaySession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var connectionsByURL: [String: [RecordingBridgeRelayConnection]] = [:]

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let conn = RecordingBridgeRelayConnection()
            connectionsByURL[url.absoluteString, default: []].append(conn)
            return conn
        }
    }

    func requestedRelayURLs() -> [String] {
        lock.withLock { Array(connectionsByURL.keys) }
    }

    func sentPayloads(forURLs urls: Set<String>? = nil, containing substring: String? = nil) -> [String] {
        let all: [String] = lock.withLock {
            let selected: [RecordingBridgeRelayConnection] = if let urls {
                urls.flatMap { connectionsByURL[$0] ?? [] }
            } else {
                connectionsByURL.values.flatMap { $0 }
            }
            return selected.flatMap { $0.sentStrings() }
        }
        guard let substring else { return all }
        return all.filter { $0.contains(substring) }
    }
}

private final class RecordingBridgeRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var strings: [String] = []

    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            lock.withLock { strings.append(text) }
        }
        completionHandler(nil)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {}
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        pongReceiveHandler(nil)
    }

    func sentStrings() -> [String] {
        lock.withLock { strings }
    }
}

private final class BootstrapperStubLocationManaging: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus

    init(authorizationStatus: CLAuthorizationStatus) {
        self.authorizationStatus = authorizationStatus
    }

    func requestWhenInUseAuthorization() {}
    func requestLocation() {}
    func startUpdatingLocation() {}
    func stopUpdatingLocation() {}
}

private final class BootstrapperStubGeocoder: LocationStateGeocoding {
    func cancelGeocode() {}
    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void
    ) {
        completionHandler(nil, nil)
    }
}
