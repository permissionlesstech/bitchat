//
// IdentityRestoreNostrAndSeedCleanupTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Testing
import Tor
@testable import bitchat

@Suite("Identity Restore Nostr Queues, Bridge/Gateway & Seed Cleanup Tests")
@MainActor
struct IdentityRestoreNostrAndSeedCleanupTests {

    private final class StubRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
        func resume() {}
        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}
        func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
            completionHandler(nil)
        }
        func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {}
        func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {}
    }

    private struct StubRelaySession: NostrRelaySessionProtocol {
        func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
            StubRelayConnection()
        }
    }

    private final class StubPresenceTimer: GeohashPresenceTimerProtocol {
        var isValid = true
        func invalidate() {
            isValid = false
        }
    }

    private final class SleeperGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var continuation: CheckedContinuation<Void, Never>?

        var hasEntered: Bool {
            lock.lock()
            defer { lock.unlock() }
            return entered
        }

        func wait() async {
            await withCheckedContinuation { cont in
                lock.lock()
                entered = true
                continuation = cont
                lock.unlock()
            }
        }

        func resume() {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume()
        }
    }

    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Bool

        init(_ initial: Bool) {
            self.storage = initial
        }

        var value: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                storage = newValue
                lock.unlock()
            }
        }
    }

    private func makeIsolatedRelayManager(torIsReady: FlagBox) -> NostrRelayManager {
        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(.authorized)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>([Data(repeating: 0x01, count: 32)])
        return NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { true },
                hasMutualFavorites: { true },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
                locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
                torEnforced: { true },
                torIsReady: { torIsReady.value },
                torIsForeground: { true },
                awaitTorReady: { _ in },
                makeSession: { StubRelaySession() },
                scheduleAfter: { _, _ in },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] }
            )
        )
    }

    @Test("NostrRelayManager outbound messageQueue, confirmedSends, derived geohash map, and pendingGiftWraps clear on identity replacement and survive same-identity reload")
    func nostrRelayManagerQueuesAndDerivedIdentitiesClearOnlyOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrRelayManager.clearPendingGiftWraps()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let torReady = FlagBox(false)
            let relayManager = makeIsolatedRelayManager(torIsReady: torReady)
            defer { relayManager.resetForPanicWipe() }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x1A, count: 32)
            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: seedA)

            let conversations = ConversationStore()
            let transport = MockTransport()
            let suite = "restore-nostr-queues-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            vm.nostrRelayManager = relayManager

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                nostrRelayManager: relayManager,
                hasLinkedDevicesProvider: { false }
            )

            // Queue a pre-signed Persona A event while Tor is not ready.
            let queuedEvent = try NostrEvent(
                pubkey: identityA.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [],
                content: "queued-under-persona-a"
            ).sign(with: identityA.schnorrSigningKey())
            relayManager.sendEvent(
                queuedEvent,
                to: ["wss://relay.damus.io"],
                queueIfDisconnected: true
            )
            #expect(relayManager.messageQueue.count == 1)

            // Seed an in-flight confirmedSend from Persona A waiting for deferred/connect pools.
            let confirmedEvent = try NostrEvent(
                pubkey: identityA.publicKeyHex,
                createdAt: Date(),
                kind: .courierDrop,
                tags: [["d", "drop-a"]],
                content: "confirmed-persona-a"
            ).sign(with: identityA.schnorrSigningKey())
            var confirmedOutcomes: [Bool] = []
            let poolKey = RelayPoolKey(url: "wss://relay.damus.io", context: .nostrCourier)
            relayManager.confirmedSends[confirmedEvent.id] = NostrRelayManager.ConfirmedSendState(
                token: UUID(),
                event: confirmedEvent,
                awaitingPools: [],
                awaitingConnectPools: [poolKey],
                pendingOKCountByPool: [:],
                pendingWriteTokensByPool: [:],
                completion: { accepted in confirmedOutcomes.append(accepted) }
            )

            let derivedA = try idBridge.deriveIdentity(forGeohash: "9q8yyk")
            relayManager.recordDerivedGeohashIdentity(pubkeyHex: derivedA.publicKeyHex, geohash: "9q8yyk")
            NostrRelayManager.registerPendingGiftWrap(id: "giftwrap-persona-a")

            // 1. Same-identity reload preserves outbound queues, confirmed sends, derived geohash mapping, and pending gift-wraps.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(relayManager.messageQueue.count == 1)
            #expect(relayManager.confirmedSends.count == 1)
            #expect(confirmedOutcomes.isEmpty)
            #expect(relayManager.geohash(forDerivedPubkeyHex: derivedA.publicKeyHex) == "9q8yyk")
            #expect(NostrRelayManager.pendingGiftWrapIDs.contains("giftwrap-persona-a"))

            // 2. Replacing Persona A with Persona B purges pre-signed queues, fails pending confirmed sends, and drops derived identity mappings.
            let seedB = Data(repeating: 0x2B, count: 32)
            _ = try idBridge.importNostrIdentity(identityB, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(relayManager.messageQueue.isEmpty)
            #expect(relayManager.confirmedSends.isEmpty)
            #expect(confirmedOutcomes == [false])
            #expect(relayManager.geohash(forDerivedPubkeyHex: derivedA.publicKeyHex) == nil)
            #expect(!NostrRelayManager.pendingGiftWrapIDs.contains("giftwrap-persona-a"))
        }
    }

    @Test("BridgeService and GatewayService purge queued uplinks and re-open rendezvous under new seed while preserving user isEnabled toggles")
    func bridgeAndGatewayPurgeQueuesAndResubscribeWhilePreservingEnabledToggles() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                BridgeService.shared.resetForPanic()
                GatewayService.shared.resetForPanic()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x3A, count: 32)
            let seedB = Data(repeating: 0x4B, count: 32)
            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: seedA)

            let conversations = ConversationStore()
            let transport = MockTransport()
            let suite = "restore-bridge-gateway-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let cell = "u4pruy"
            var relaysConnected = false
            var activationAllowed = false
            var openedSubscriptions: [[String]] = []
            var closedSubscriptions = 0
            var publishedBridgeEvents: [(event: NostrEvent, cell: String)] = []
            var publishedGatewayEvents: [(event: NostrEvent, geohash: String)] = []

            let bridge = BridgeService.shared
            bridge.resetForPanic()
            bridge.locationCell = { cell }
            bridge.relaysConnected = { relaysConnected }
            bridge.deriveIdentity = { targetCell in
                try idBridge.deriveIdentity(forGeohash: "bridge:\(targetCell)")
            }
            bridge.openSubscription = { cells in openedSubscriptions.append(cells) }
            bridge.closeSubscription = { closedSubscriptions += 1 }
            // Another test can leave the app's closure on the shared bridge.
            bridge.isSubscriptionRegistered = { true }
            bridge.publishToRelays = { event, targetCell, _ in
                publishedBridgeEvents.append((event, targetCell))
            }
            bridge.scheduleTimer = { _, _ in }
            bridge.setEnabled(true)
            #expect(bridge.isEnabled)
            #expect(openedSubscriptions.count == 1)

            // Deposit a mesh peer uplink into BridgeService while relays are offline.
            let peerSigner = try NostrIdentity.generate()
            let bridgeMeshEvent = try NostrProtocol.createBridgeMeshEvent(
                content: "persona-a-carried-mesh",
                cell: cell,
                senderIdentity: peerSigner,
                nickname: "meshpeer",
                meshSenderID: "1122334455667788",
                meshTimestampMs: UInt64(Date().timeIntervalSince1970 * 1000)
            )
            let toBridgeCarrier = try #require(
                NostrCarrierPacket(direction: .toBridge, geohash: cell, event: bridgeMeshEvent)
            )
            bridge.handleMeshCarrier(
                toBridgeCarrier,
                from: PeerID(str: "1122334455667788"),
                directedToUs: true
            )

            // Configure GatewayService with both a deposited mesh uplink and a held own feed uplink.
            let gateway = GatewayService.shared
            gateway.resetForPanic()
            gateway.relaysConnected = { relaysConnected }
            gateway.networkActivationAllowed = { activationAllowed }
            gateway.availableGatewayPeers = { [PeerID(str: "9988776655443322")] }
            gateway.sendToGatewayPeer = { _, _ in true }
            gateway.publishToRelays = { event, gh in
                publishedGatewayEvents.append((event, gh))
            }
            gateway.scheduleDrainTimer = { _, _ in }
            gateway.setEnabled(true)
            #expect(gateway.isEnabled)

            let gatewayDepositedEvent = try NostrEvent(
                pubkey: peerSigner.publicKeyHex,
                createdAt: Date(),
                kind: .ephemeralEvent,
                tags: [["g", cell]],
                content: "persona-a-gateway-deposit"
            ).sign(with: peerSigner.schnorrSigningKey())
            let toGatewayCarrier = try #require(
                NostrCarrierPacket(direction: .toGateway, geohash: cell, event: gatewayDepositedEvent)
            )
            let toGatewayPayload = try #require(toGatewayCarrier.encode())
            gateway.handleMeshCarrier(
                toGatewayPayload,
                from: PeerID(str: "1122334455667788"),
                directedToUs: true
            )

            let personaAOwnFeedEvent = try NostrEvent(
                pubkey: identityA.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", cell]],
                content: "persona-a-held-feed-note"
            ).sign(with: identityA.schnorrSigningKey())
            #expect(gateway.uplinkViaMesh(event: personaAOwnFeedEvent, geohash: cell))

            // Replace Persona A with Persona B (new Nostr key + new device seed).
            _ = try idBridge.importNostrIdentity(identityB, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            // User toggles MUST remain enabled (restore is not panic wipe).
            #expect(bridge.isEnabled)
            #expect(gateway.isEnabled)
            // Bridge rendezvous subscription must have closed and re-opened for the new identity/seed.
            #expect(closedSubscriptions >= 1)
            #expect(openedSubscriptions.count >= 2)

            // Reconnect relays & open network gate: pre-restore Persona A uplinks must NOT flush.
            relaysConnected = true
            activationAllowed = true
            bridge.flushQueuedUplinks()
            gateway.flushQueuedUplinks()
            gateway.publishHeldOwnUplinks()

            #expect(!publishedBridgeEvents.contains(where: { $0.event.id == bridgeMeshEvent.id }))
            #expect(publishedGatewayEvents.isEmpty)

            // Bridge presence heartbeat immediately uses Persona B's new derived seed identity.
            let expectedPersonaBBridgePubkey = try idBridge.deriveIdentity(forGeohash: "bridge:\(cell)").publicKeyHex
            bridge.publishPresence()
            #expect(publishedBridgeEvents.contains(where: { $0.event.pubkey == expectedPersonaBBridgePubkey }))
        }
    }

    @Test("HomeFeedManager, LocationNotesPool, participantTracker, and locationPresenceStore drop Persona A derived pubkey and feed state while keeping active geohash channel")
    func geohashFeedAndParticipantStateDropPreviousDerivedIdentityOnRestore() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                HomeFeedManager.shared.resetForPanic()
                LocationNotesPool.shared.resetForPanic()
                LocationNotesDependencies.clearCachedIdentitiesForPanic()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let torReady = FlagBox(false)
            let relayManager = makeIsolatedRelayManager(torIsReady: torReady)
            defer { relayManager.resetForPanicWipe() }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x5A, count: 32)
            let seedB = Data(repeating: 0x6B, count: 32)
            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: seedA)

            let conversations = ConversationStore()
            let transport = MockTransport()
            let suite = "restore-geo-feed-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            vm.nostrRelayManager = relayManager

            let sleeperGate = SleeperGate()
            var broadcastPresenceEvents: [NostrEvent] = []
            var scheduledPresenceTimerCount = 0
            let cityChannel = GeohashChannel(level: .city, geohash: "9q8yy")
            let presenceService = GeohashPresenceService(
                availableChannelsProvider: { [cityChannel] },
                isLocationAuthorized: { true },
                locationChanges: Just([cityChannel]).eraseToAnyPublisher(),
                torReadyPublisher: Empty().eraseToAnyPublisher(),
                torIsReady: { true },
                torIsForeground: { true },
                deriveIdentity: { try idBridge.deriveIdentity(forGeohash: $0) },
                clearIdentityCache: { idBridge.clearInMemoryCaches() },
                relayLookup: { _, _ in ["wss://relay.damus.io"] },
                relaySender: { event, _ in broadcastPresenceEvents.append(event) },
                sleeper: { _ in await sleeperGate.wait() },
                scheduleTimer: { _, _ in
                    scheduledPresenceTimerCount += 1
                    return StubPresenceTimer()
                }
            )
            defer { presenceService.stopForPanic() }
            presenceService.start()
            presenceService.performHeartbeat()
            let presenceSleeping = await TestHelpers.waitUntil(
                { sleeperGate.hasEntered },
                timeout: TestConstants.settleTimeout
            )
            #expect(presenceSleeping)
            let timerCountBeforeRestore = scheduledPresenceTimerCount

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                nostrRelayManager: relayManager,
                geohashPresenceService: presenceService,
                hasLinkedDevicesProvider: { false }
            )

            let geohash = "u4pruy"
            let channel = GeohashChannel(level: .neighborhood, geohash: geohash)
            vm.locationManager.markTeleported(for: geohash, true)
            vm.locationManager.select(.location(channel))
            let teleportReady = await TestHelpers.waitUntil(
                { vm.isTeleported },
                timeout: TestConstants.settleTimeout
            )
            #expect(teleportReady)
            vm.activeChannel = .location(channel)
            vm.locationPresenceStore.setCurrentGeohash(geohash)
            vm.participantTracker.setActiveGeohash(geohash)

            let derivedA = try idBridge.deriveIdentity(forGeohash: geohash)
            let derivedPubkeyA = derivedA.publicKeyHex.lowercased()
            vm.recordGeoParticipant(pubkeyHex: derivedPubkeyA, seenAt: Date())
            vm.locationPresenceStore.setNickname("PersonaA", for: derivedPubkeyA)
            vm.locationPresenceStore.markTeleported(derivedPubkeyA)

            // Seed LocationNotesPool.shared and HomeFeedManager.shared with a Persona A place note.
            _ = LocationNotesPool.shared.acquire(geohash)
            HomeFeedManager.shared.activate(bookmarks: [geohash], followedPubkeys: [])
            let noteEvent = try NostrEvent(
                pubkey: derivedA.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", geohash], ["n", "PersonaA"]],
                content: "persona-a-place-note"
            ).sign(with: derivedA.schnorrSigningKey())
            LocationNotesPool.shared.injectCarriedEvent(noteEvent, geohash: geohash)
            let feedPopulated = await TestHelpers.waitUntil(
                {
                    LocationNotesPool.shared.activeNoteCounts()[geohash] == 1
                        && !HomeFeedManager.shared.items.isEmpty
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(feedPopulated)

            // Replace Persona A with Persona B (new Nostr key + new device seed).
            _ = try idBridge.importNostrIdentity(identityB, deviceSeed: seedB)
            let derivedB = try idBridge.deriveIdentity(forGeohash: geohash)
            let derivedPubkeyB = derivedB.publicKeyHex.lowercased()
            #expect(derivedPubkeyA != derivedPubkeyB)

            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            // Resume the pre-restore decorrelation sleeper: no Persona A presence event may fire,
            // and the running service re-armed its next heartbeat timer for Persona B.
            sleeperGate.resume()
            await Task.yield()
            try? await Task.sleep(nanoseconds: 50_000_000)
            await Task.yield()
            #expect(broadcastPresenceEvents.isEmpty)
            #expect(scheduledPresenceTimerCount > timerCountBeforeRestore)

            #expect(LocationNotesPool.shared.activeNoteCounts().isEmpty)
            #expect(HomeFeedManager.shared.items.isEmpty)
            #expect(vm.locationPresenceStore.currentGeohash == geohash)
            #expect(vm.locationPresenceStore.geoNicknames[derivedPubkeyA] == nil)
            #expect(!vm.locationPresenceStore.teleportedGeo.contains(derivedPubkeyA))
            #expect(vm.locationPresenceStore.teleportedGeo.contains(derivedPubkeyB))

            let peopleRefresh = vm.participantTracker.pendingRefreshTask
            await peopleRefresh?.value
            let visibleIDs = Set(vm.participantTracker.visiblePeople.map(\.id))
            #expect(!visibleIDs.contains(derivedPubkeyA))
            #expect(visibleIDs.contains(derivedPubkeyB))
        }
    }

    @Test("Device-seed-only rotation and Nostr-only existing sessions trigger full replacement cleanup while empty Keychains do not")
    func seedOnlyRotationAndNostrOnlyExistingSessionTriggerFullReplacementCleanup() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrRelayManager.clearPendingGiftWraps()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            // Case 1: Fresh empty Keychain restore returns nil previousNostrIdentity (does not auto-create one).
            do {
                let emptyKeychain = PreviewKeychainManager()
                let emptyBridge = NostrIdentityBridge(keychain: emptyKeychain)
                let emptyFavorites = FavoritesPersistenceService(keychain: emptyKeychain)
                let emptyGroups = GroupStore(keychain: emptyKeychain, persistsToDisk: false)
                let freshPayload = IdentityBackupPayload(
                    nickname: "fresh",
                    noiseStaticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                    ed25519SigningPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                    nostrPrivateKey: try NostrIdentity.generate().privateKey,
                    nostrDeviceSeed: Data(repeating: 0xAA, count: 32),
                    favorites: [],
                    groups: []
                )
                let previous = try IdentityRecoveryKit.restore(
                    payload: freshPayload,
                    keychain: emptyKeychain,
                    idBridge: emptyBridge,
                    favorites: emptyFavorites,
                    groupStore: emptyGroups
                )
                #expect(previous == nil)
            }

            // Case 2: Nostr-only existing session (noiseStaticKey and ed25519SigningKey absent from Keychain)
            // still detects replacement of existing Nostr identity and wipes favorites, groups, and outboxes.
            do {
                let keychain = PreviewKeychainManager()
                let idBridge = NostrIdentityBridge(keychain: keychain)
                let favorites = FavoritesPersistenceService(keychain: keychain)
                let identityA = try NostrIdentity.generate()
                let identityB = try NostrIdentity.generate()
                _ = try idBridge.importNostrIdentity(identityA, deviceSeed: Data(repeating: 0x11, count: 32))
                // Explicitly ensure BLE keys are absent from Keychain.
                _ = keychain.deleteIdentityKey(forKey: "noiseStaticKey")
                _ = keychain.deleteIdentityKey(forKey: "ed25519SigningKey")

                let conversations = ConversationStore()
                let transport = MockTransport()
                let suite = "restore-nostr-only-\(UUID().uuidString)"
                let storage = UserDefaults(suiteName: suite) ?? .standard
                storage.removePersistentDomain(forName: suite)
                defer { storage.removePersistentDomain(forName: suite) }

                let vm = ChatViewModel(
                    keychain: keychain,
                    idBridge: idBridge,
                    identityManager: MockIdentityManager(keychain),
                    transport: transport,
                    conversations: conversations,
                    locationManager: LocationChannelManager(storage: storage),
                    userDefaults: storage,
                    panicMediaWipe: {}
                )
                let model = PrivateConversationModel(
                    chatViewModel: vm,
                    conversations: conversations,
                    favoritesService: favorites,
                    nostrIdentityBridge: idBridge,
                    hasLinkedDevicesProvider: { false }
                )

                let staleFavNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
                favorites.addFavorite(
                    peerNoisePublicKey: staleFavNoise,
                    peerNostrPublicKey: nil,
                    peerNickname: "StalePersonaAFriend"
                )
                let creator = GroupMember(
                    fingerprint: Data(repeating: 0xCC, count: 32).hexEncodedString(),
                    signingKey: Data(repeating: 0xDD, count: 32),
                    nickname: "personaA"
                )
                _ = try #require(vm.groupStore.createGroup(named: "PersonaAGroup", creator: creator))
                let offlinePeer = PeerID(str: "1234567890abcdef")
                vm.messageRouter.sendPrivate("nostr-only-outbox", to: offlinePeer, recipientNickname: "Bob", messageID: "msg-nostr-only")

                let payloadB = IdentityBackupPayload(
                    nickname: "personaB",
                    noiseStaticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                    ed25519SigningPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                    nostrPrivateKey: identityB.privateKey,
                    nostrDeviceSeed: Data(repeating: 0x22, count: 32),
                    favorites: [],
                    groups: []
                )
                let previous = try IdentityRecoveryKit.restore(
                    payload: payloadB,
                    keychain: keychain,
                    idBridge: idBridge,
                    favorites: favorites,
                    groupStore: vm.groupStore
                )
                #expect(previous?.publicKeyHex == identityA.publicKeyHex)
                #expect(favorites.favorites.isEmpty)
                #expect(vm.groupStore.groups.isEmpty)

                model.reloadIdentityAfterRestore(previousNostrIdentity: previous)
                transport.connectedPeers.insert(offlinePeer)
                vm.messageRouter.flushOutbox(for: offlinePeer)
                #expect(transport.sentPrivateMessages.isEmpty)
            }

            // Case 3: Backup/device-link that rotates ONLY nostrDeviceSeed (same Noise, Ed25519, and primary Nostr key)
            // resets all seed-derived geohash/bridge state while preserving primary contacts and DM outbox.
            do {
                let torReady = FlagBox(false)
                let relayManager = makeIsolatedRelayManager(torIsReady: torReady)
                defer { relayManager.resetForPanicWipe() }

                let keychain = PreviewKeychainManager()
                let idBridge = NostrIdentityBridge(keychain: keychain)
                let favorites = FavoritesPersistenceService(keychain: keychain)
                let noiseKey = Curve25519.KeyAgreement.PrivateKey()
                let signingKey = Curve25519.Signing.PrivateKey()
                let sharedNostr = try NostrIdentity.generate()
                let seedA = Data(repeating: 0x7A, count: 32)
                let seedB = Data(repeating: 0x8B, count: 32)

                _ = keychain.saveIdentityKey(noiseKey.rawRepresentation, forKey: "noiseStaticKey")
                _ = keychain.saveIdentityKey(signingKey.rawRepresentation, forKey: "ed25519SigningKey")
                _ = try idBridge.importNostrIdentity(sharedNostr, deviceSeed: seedA)

                let conversations = ConversationStore()
                let transport = MockTransport()
                let suite = "restore-seed-only-\(UUID().uuidString)"
                let storage = UserDefaults(suiteName: suite) ?? .standard
                storage.removePersistentDomain(forName: suite)
                defer { storage.removePersistentDomain(forName: suite) }

                let vm = ChatViewModel(
                    keychain: keychain,
                    idBridge: idBridge,
                    identityManager: MockIdentityManager(keychain),
                    transport: transport,
                    conversations: conversations,
                    locationManager: LocationChannelManager(storage: storage),
                    userDefaults: storage,
                    panicMediaWipe: {}
                )
                vm.nostrRelayManager = relayManager

                let model = PrivateConversationModel(
                    chatViewModel: vm,
                    conversations: conversations,
                    favoritesService: favorites,
                    nostrIdentityBridge: idBridge,
                    nostrRelayManager: relayManager,
                    hasLinkedDevicesProvider: { false }
                )

                let derivedSeedA = try idBridge.deriveIdentity(forGeohash: "9q8yyk")
                let derivedSeedAPubkey = derivedSeedA.publicKeyHex
                relayManager.recordDerivedGeohashIdentity(pubkeyHex: derivedSeedAPubkey, geohash: "9q8yyk")
                let queuedGeoEvent = try NostrEvent(
                    pubkey: derivedSeedAPubkey,
                    createdAt: Date(),
                    kind: .ephemeralEvent,
                    tags: [["g", "9q8yyk"]],
                    content: "seed-a-geo-chat"
                ).sign(with: derivedSeedA.schnorrSigningKey())
                relayManager.sendEvent(
                    queuedGeoEvent,
                    to: ["wss://relay.damus.io"],
                    isolationContext: .nostrGeo("9q8yyk"),
                    queueIfDisconnected: true
                )
                let queuedDMEvent = try NostrEvent(
                    pubkey: sharedNostr.publicKeyHex,
                    createdAt: Date(),
                    kind: .giftWrap,
                    tags: [["p", sharedNostr.publicKeyHex]],
                    content: "same-primary-dm"
                ).sign(with: sharedNostr.schnorrSigningKey())
                relayManager.sendEvent(
                    queuedDMEvent,
                    to: ["wss://relay.damus.io"],
                    isolationContext: .nostrDM,
                    queueIfDisconnected: true
                )
                #expect(relayManager.messageQueue.count == 2)

                vm.markGeoDeliveryAckSent("geo-ack-seed-a", fromIdentity: derivedSeedAPubkey)
                vm.locationPresenceStore.setNickname("SeedANick", for: derivedSeedAPubkey)
                let keptFavNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
                favorites.addFavorite(
                    peerNoisePublicKey: keptFavNoise,
                    peerNostrPublicKey: nil,
                    peerNickname: "SamePrimaryFriend"
                )
                let offlinePeer = PeerID(str: "fedcba0987654321")
                vm.messageRouter.sendPrivate("same-primary-outbox", to: offlinePeer, recipientNickname: "Alice", messageID: "msg-seed-only")

                let rotatedSeedPayload = IdentityBackupPayload(
                    nickname: "samePrimaryRotatedSeed",
                    noiseStaticPrivateKey: noiseKey.rawRepresentation,
                    ed25519SigningPrivateKey: signingKey.rawRepresentation,
                    nostrPrivateKey: sharedNostr.privateKey,
                    nostrDeviceSeed: seedB,
                    favorites: [],
                    groups: []
                )
                let previous = try IdentityRecoveryKit.restore(
                    payload: rotatedSeedPayload,
                    keychain: keychain,
                    idBridge: idBridge,
                    favorites: favorites,
                    groupStore: vm.groupStore
                )
                model.reloadIdentityAfterRestore(previousNostrIdentity: previous)

                // Seed-derived geohash state is wiped:
                #expect(relayManager.geohash(forDerivedPubkeyHex: derivedSeedAPubkey) == nil)
                #expect(relayManager.messageQueue.map(\.event.id) == [queuedDMEvent.id])
                #expect(vm.sentGeoDeliveryAcks.isEmpty)
                #expect(vm.locationPresenceStore.geoNicknames.isEmpty)

                // Primary identity contacts and DM outbox are preserved across same-identity seed sync:
                #expect(favorites.favorites.count == 1)
                transport.connectedPeers.insert(offlinePeer)
                vm.messageRouter.flushOutbox(for: offlinePeer)
                #expect(transport.sentPrivateMessages.count == 1)
            }
        }
    }

    @Test("Rolled-back restore after Nostr import failure does not poison replacement generations or wipe state on subsequent same-identity reload")
    func rolledBackRestoreDoesNotWipeStateOnSubsequentSameIdentityReload() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
                BridgeService.shared.resetForPanic()
                GatewayService.shared.resetForPanic()
                HomeFeedManager.shared.resetForPanic()
                LocationNotesPool.shared.resetForPanic()
                LocationNotesDependencies.clearCachedIdentitiesForPanic()
            }

            let baseKeychain = PreviewKeychainManager()
            let keychain = PrekeySaveFailingKeychain(wrapped: baseKeychain)
            let noiseA = Curve25519.KeyAgreement.PrivateKey()
            let signA = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(noiseA.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signA.rawRepresentation, forKey: "ed25519SigningKey")

            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x31, count: 32)
            let seedB = Data(repeating: 0x32, count: 32)

            // Initialize PrivateConversationModel BEFORE importing identityA (exercises the
            // nil-initial-observation path where generation rollback is required).
            let suite = "restore-rollback-gen-\(UUID().uuidString)"
            let storage = try #require(UserDefaults(suiteName: suite))
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let conversations = ConversationStore()
            let transport = MockTransport()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let favorites = FavoritesPersistenceService(keychain: keychain)
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                favoritesService: favorites,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: seedA)
            let generationsBeforeRollback = idBridge.captureReplacementGenerations()

            // Seed Persona A DM outbox message.
            let peer = PeerID(str: "1122334455667788")
            vm.messageRouter.sendPrivate("persona-a-must-survive", to: peer, recipientNickname: "Alice", messageID: "msg-rollback-safe")

            // Attempt restoring Persona B with a simulated Keychain write failure on prekeys
            // (after NostrIdentityBridge already imported Persona B), triggering rollback to A.
            let personaBPayload = IdentityBackupPayload(
                nickname: "personaB",
                noiseStaticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                ed25519SigningPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                nostrPrivateKey: identityB.privateKey,
                nostrDeviceSeed: seedB,
                favorites: [],
                groups: []
            )
            keychain.failNextPrekeySave = true
            #expect(throws: IdentityRecoveryError.persistenceFailed) {
                _ = try IdentityRecoveryKit.restore(
                    payload: personaBPayload,
                    keychain: keychain,
                    idBridge: idBridge,
                    favorites: favorites,
                    groupStore: vm.groupStore
                )
            }
            #expect(idBridge.captureReplacementGenerations() == generationsBeforeRollback)
            #expect(idBridge.existingNostrIdentityIfPresent()?.publicKeyHex == identityA.publicKeyHex)

            // Subsequent valid same-identity restore of Persona A must NOT wipe Persona A's outbox.
            let validSameIdentityPayload = IdentityBackupPayload(
                nickname: "personaA",
                noiseStaticPrivateKey: noiseA.rawRepresentation,
                ed25519SigningPrivateKey: signA.rawRepresentation,
                nostrPrivateKey: identityA.privateKey,
                nostrDeviceSeed: seedA,
                favorites: [],
                groups: []
            )
            let previous = try IdentityRecoveryKit.restore(
                payload: validSameIdentityPayload,
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previous)

            transport.connectedPeers.insert(peer)
            vm.messageRouter.flushOutbox(for: peer)
            #expect(transport.sentPrivateMessages.count == 1)
        }
    }

    @Test("Active HomeFeedManager and pooled LocationNotesManager wipe pre-restore notes and resume subscriptions under the restored identity")
    func activeFeedsResumeSubscriptionsAfterIdentityChangeReset() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            var currentPublicIdentity = try NostrIdentity.generate()
            var currentDerivedIdentity = try NostrIdentity.generate()
            let replacementPublicIdentity = try NostrIdentity.generate()
            let replacementDerivedIdentity = try NostrIdentity.generate()
            let followedAuthor = try NostrIdentity.generate()

            var placeSubscribeIDs: [String] = []
            var placeHandlers: [String: (NostrEvent) -> Void] = [:]
            let pool = LocationNotesPool { geohash in
                let deps = LocationNotesDependencies(
                    relayLookup: { _, _ in ["wss://relay.place.example"] },
                    subscribe: { _, id, _, handler, onEOSE in
                        placeSubscribeIDs.append(id)
                        placeHandlers[id] = handler
                        onEOSE?()
                    },
                    unsubscribe: { id in
                        placeHandlers.removeValue(forKey: id)
                    },
                    sendEvent: { _, _ in },
                    deriveIdentity: { _ in currentDerivedIdentity },
                    now: Date.init,
                    anyRelayConnected: { _ in true },
                    publicIdentity: { currentPublicIdentity }
                )
                return LocationNotesManager(geohash: geohash, dependencies: deps)
            }

            // Simulate a visible PlaceFeedView holding an acquired pooled manager.
            let openPlaceManager = pool.acquire("u4pruy")
            defer { pool.release(openPlaceManager) }
            #expect(placeSubscribeIDs.count == 1)
            let initialPlaceSubID = try #require(placeSubscribeIDs.last)
            let preRestorePlaceNote = try NostrEvent(
                pubkey: currentDerivedIdentity.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", "u4pruy"]],
                content: "pre-restore-place-note"
            ).sign(with: currentDerivedIdentity.schnorrSigningKey())
            placeHandlers[initialPlaceSubID]?(preRestorePlaceNote)
            #expect(openPlaceManager.notes.count == 1)
            let initialSuffix = openPlaceManager.ownIdentitySuffix

            var followingSubscribeFilters: [NostrFilter] = []
            var followingHandlers: [String: (NostrEvent) -> Void] = [:]
            let homeFeed = HomeFeedManager(
                dependencies: HomeFeedDependencies(
                    acquirePlaceManager: { pool.acquire($0) },
                    releasePlaceManager: { pool.release($0) },
                    subscribeDefaultRelays: { filter, id, handler, onEOSE in
                        followingSubscribeFilters.append(filter)
                        followingHandlers[id] = handler
                        onEOSE?()
                    },
                    unsubscribe: { id in
                        followingHandlers.removeValue(forKey: id)
                    },
                    sendDefaultRelays: { _ in },
                    publicIdentity: { currentPublicIdentity },
                    ensureProfiles: { _ in },
                    isNetworkActivationAllowed: { true },
                    now: Date.init,
                    isPublicHandleEnabled: { true }
                )
            )
            homeFeed.activate(
                bookmarks: ["u4pruy"],
                followedPubkeys: [followedAuthor.publicKeyHex]
            )
            defer { homeFeed.resetForPanic() }

            let preRestoreFollowNote = try NostrEvent(
                pubkey: followedAuthor.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [],
                content: "pre-restore-follow-note"
            ).sign(with: followedAuthor.schnorrSigningKey())
            for handler in followingHandlers.values {
                handler(preRestoreFollowNote)
            }
            #expect(!homeFeed.items.isEmpty)
            let subCountBeforeReset = followingSubscribeFilters.count

            // Rotate identities and invoke the identity-change resets (PlaceFeedView and HomeFeedView remain mounted).
            currentPublicIdentity = replacementPublicIdentity
            currentDerivedIdentity = replacementDerivedIdentity
            pool.resetForIdentityChange()
            homeFeed.resetForIdentityChange()

            // Pre-restore items/notes are cleared, the retained openPlaceManager updated its ownIdentitySuffix
            // and re-subscribed in place, and HomeFeedManager remained active and re-subscribed with the new own pubkey.
            #expect(openPlaceManager.notes.isEmpty)
            #expect(openPlaceManager.ownIdentitySuffix != initialSuffix)
            #expect(openPlaceManager.ownIdentitySuffix == String(replacementDerivedIdentity.publicKeyHex.lowercased().suffix(4)))
            #expect(placeSubscribeIDs.count == 2)
            #expect(homeFeed.items.isEmpty)
            #expect(followingSubscribeFilters.count == subCountBeforeReset + 1)
            #expect(followingSubscribeFilters.last?.authors?.contains(replacementPublicIdentity.publicKeyHex.lowercased()) == true)

            // Post-restore events stream directly into the already-mounted managers without re-appearing views.
            let postRestorePlaceSubID = try #require(placeSubscribeIDs.last)
            let postRestorePlaceNote = try NostrEvent(
                pubkey: replacementDerivedIdentity.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", "u4pruy"]],
                content: "post-restore-place-note"
            ).sign(with: replacementDerivedIdentity.schnorrSigningKey())
            placeHandlers[postRestorePlaceSubID]?(postRestorePlaceNote)
            #expect(openPlaceManager.notes.map(\.content) == ["post-restore-place-note"])
        }
    }

    @Test("BridgeService preserves radio-wins reconciliation aliases across seed-only rotation and clears them on full persona replacement")
    func bridgeServicePreservesRadioAliasesOnSeedOnlyRotationAndClearsOnFullReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suite = "restore-bridge-alias-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            let bridge = BridgeService(defaults: defaults)
            bridge.locationCell = { "u4pruy" }
            bridge.relaysConnected = { true }
            bridge.openSubscription = { _ in }
            bridge.closeSubscription = {}
            var injectedIDs: [String] = []
            var removedIDs: [String] = []
            bridge.injectInbound = { msg in
                injectedIDs.append(msg.messageID)
            }
            bridge.removeInjectedInbound = { id in
                removedIDs.append(id)
            }
            bridge.setEnabled(true)

            // 1. Seed-only rotation (`preserveTimelineReconciliationState: true`) retains radio alias so
            // a later authenticated BLE packet still retracts the bridge-injected row from `#mesh`.
            let senderHex = "0011223344556677"
            let ts1: UInt64 = 1_750_000_000_000
            let content1 = "bridge-first-retained-across-seed-sync"
            let radioID1 = MeshMessageIdentity.stableID(senderIDHex: senderHex, timestampMs: ts1, content: content1)
            let event1 = try NostrProtocol.createBridgeMeshEvent(
                content: content1,
                cell: "u4pruy",
                senderIdentity: NostrIdentity.generate(),
                nickname: "Neighbor",
                meshSenderID: senderHex,
                meshTimestampMs: ts1
            )
            bridge.handleRendezvousEvent(event1)
            #expect(injectedIDs == [event1.id])

            bridge.resetSessionForIdentityChange(preserveTimelineReconciliationState: true)
            bridge.handleAuthenticatedRadioMessage(messageID: radioID1)
            #expect(removedIDs == [event1.id])

            // 2. Full persona replacement (`preserveTimelineReconciliationState: false`) clears radio aliases.
            removedIDs.removeAll()
            let ts2: UInt64 = 1_750_000_001_000
            let content2 = "bridge-first-wiped-on-full-restore"
            let radioID2 = MeshMessageIdentity.stableID(senderIDHex: senderHex, timestampMs: ts2, content: content2)
            let event2 = try NostrProtocol.createBridgeMeshEvent(
                content: content2,
                cell: "u4pruy",
                senderIdentity: NostrIdentity.generate(),
                nickname: "Neighbor",
                meshSenderID: senderHex,
                meshTimestampMs: ts2
            )
            bridge.handleRendezvousEvent(event2)
            bridge.resetSessionForIdentityChange(preserveTimelineReconciliationState: false)
            bridge.handleAuthenticatedRadioMessage(messageID: radioID2)
            #expect(removedIDs.isEmpty)
        }
    }

    @Test("PrivateConversationModel stores only a one-way device-seed fingerprint, LocationNotesManager recovers from .noRelays after reset, and seed-only reset preserves primary-signed public-handle geo posts")
    func seedFingerprintHygieneNoRelaysRecoveryAndPublicHandleGeoPostPreservation() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            // 1. PrivateConversationModel never holds raw 32-byte deviceSeed material in memory.
            let keychain = PreviewKeychainManager()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let primaryIdentity = try NostrIdentity.generate()
            let secretSeed = Data((0..<32).map { UInt8(0xA0 &+ $0) })
            _ = try idBridge.importNostrIdentity(primaryIdentity, deviceSeed: secretSeed)

            let suite = "restore-seed-hygiene-\(UUID().uuidString)"
            let storage = try #require(UserDefaults(suiteName: suite))
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let conversations = ConversationStore()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )
            for child in Mirror(reflecting: model).children {
                if let rawData = child.value as? Data {
                    #expect(rawData != secretSeed)
                }
            }

            // 2. A mounted LocationNotesManager in `.noRelays` retains `.noRelays` across `resetForIdentityChange`
            // so a subsequent `relayDirectoryUpdates` signal automatically subscribes once geo relays load.
            var directoryRelays: [String] = []
            let directorySubject = PassthroughSubject<Void, Never>()
            var subscribedCount = 0
            let placeManager = LocationNotesManager(
                geohash: "u4pruy",
                dependencies: LocationNotesDependencies(
                    relayLookup: { _, _ in directoryRelays },
                    subscribe: { _, _, _, _, onEOSE in
                        subscribedCount += 1
                        onEOSE?()
                    },
                    unsubscribe: { _ in },
                    sendEvent: { _, _ in },
                    deriveIdentity: { _ in primaryIdentity },
                    now: Date.init,
                    relayDirectoryUpdates: directorySubject.eraseToAnyPublisher(),
                    anyRelayConnected: { _ in true },
                    publicIdentity: { primaryIdentity }
                )
            )
            defer { placeManager.resetForPanic() }
            #expect(placeManager.state == .noRelays)
            #expect(subscribedCount == 0)

            placeManager.resetForIdentityChange()
            #expect(placeManager.state == .noRelays)

            directoryRelays = ["wss://relay.place.example"]
            directorySubject.send(())
            let recoveredFromNoRelays = await TestHelpers.waitUntil(
                { subscribedCount == 1 && placeManager.state == .ready },
                timeout: TestConstants.settleTimeout
            )
            #expect(recoveredFromNoRelays)

            // 3. Seed-only reset preserves queued primary-signed `.publicHandle` posts AND third-party
            // mesh peer uplinks accepted by `GatewayService` on `.nostrGeo(...)`, while dropping retired-seed
            // `.placePersona` `.nostrGeo(...)` posts (and pruning retired-seed `GatewayService.heldOwnUplinks`).
            let torReady = FlagBox(false)
            let relayManager = makeIsolatedRelayManager(torIsReady: torReady)
            defer { relayManager.resetForPanicWipe() }

            let gatewaySuite = "restore-gateway-peer-uplink-\(UUID().uuidString)"
            let gatewayDefaults = try #require(UserDefaults(suiteName: gatewaySuite))
            gatewayDefaults.removePersistentDomain(forName: gatewaySuite)
            defer { gatewayDefaults.removePersistentDomain(forName: gatewaySuite) }
            let gateway = GatewayService(defaults: gatewayDefaults)
            gateway.setEnabled(true)
            gateway.relaysConnected = { true }
            gateway.publishToRelays = { event, geo in
                relayManager.sendEvent(
                    event,
                    to: ["wss://relay.damus.io"],
                    isolationContext: .nostrGeo(geo),
                    queueIfDisconnected: true
                )
            }

            let derivedSeedIdentity = try NostrIdentity.generate()
            let neighborIdentity = try NostrIdentity.generate()
            let publicHandleGeoPost = try NostrEvent(
                pubkey: primaryIdentity.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", "u4pruy"]],
                content: "public-handle-place-post"
            ).sign(with: primaryIdentity.schnorrSigningKey())
            let derivedPersonaGeoPost = try NostrEvent(
                pubkey: derivedSeedIdentity.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", "u4pruy"]],
                content: "retired-seed-place-post"
            ).sign(with: derivedSeedIdentity.schnorrSigningKey())
            let neighborCarriedEvent = try NostrEvent(
                pubkey: neighborIdentity.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [["g", "u4pruy"]],
                content: "peer-carried-gateway-uplink"
            ).sign(with: neighborIdentity.schnorrSigningKey())
            let neighborCarrier = try #require(
                NostrCarrierPacket(direction: .toGateway, geohash: "u4pruy", event: neighborCarriedEvent)
            )
            gateway.handleMeshCarrier(neighborCarrier.encode()!, from: PeerID(str: "1234567890abcdef"), directedToUs: true)
            #expect(gateway.hasPublishedPeerCarriedUplink(eventID: neighborCarriedEvent.id))

            relayManager.sendEvent(
                publicHandleGeoPost,
                to: ["wss://relay.damus.io"],
                isolationContext: .nostrGeo("u4pruy"),
                queueIfDisconnected: true
            )
            relayManager.sendEvent(
                derivedPersonaGeoPost,
                to: ["wss://relay.damus.io"],
                isolationContext: .nostrGeo("u4pruy"),
                queueIfDisconnected: true
            )
            #expect(relayManager.messageQueue.count == 3)

            relayManager.resetDerivedGeohashStateForSeedChange(
                retainedPrimaryPublicKeyHex: primaryIdentity.publicKeyHex,
                isPreservedPeerCarriedEventID: { gateway.hasPublishedPeerCarriedUplink(eventID: $0) }
            )
            #expect(
                Set(relayManager.messageQueue.map(\.event.id))
                    == Set([publicHandleGeoPost.id, neighborCarriedEvent.id])
            )

            // 4. BridgeService notifies `onActiveCellChanged(nil)` when an identity reset clears an active
            // rendezvous cell and no replacement cell is currently available.
            let bridgeSuite = "restore-bridge-nil-cell-\(UUID().uuidString)"
            let bridgeDefaults = try #require(UserDefaults(suiteName: bridgeSuite))
            bridgeDefaults.removePersistentDomain(forName: bridgeSuite)
            defer { bridgeDefaults.removePersistentDomain(forName: bridgeSuite) }
            let bridge = BridgeService(defaults: bridgeDefaults)
            var currentCell: String? = "u4pruy"
            var observedCells: [String?] = []
            bridge.locationCell = { currentCell }
            bridge.relaysConnected = { true }
            bridge.openSubscription = { _ in }
            bridge.closeSubscription = {}
            bridge.onActiveCellChanged = { observedCells.append($0) }
            bridge.setEnabled(true)
            #expect(observedCells == ["u4pruy"])

            currentCell = nil
            bridge.resetSessionForIdentityChange(preserveTimelineReconciliationState: true)
            #expect(bridge.activeCell == nil)
            #expect(observedCells == ["u4pruy", nil])
        }
    }

    @Test("Same-primary seed-only restore preserves offline and relay-queued peer .toBridge uplinks while dropping retired-seed own bridge events")
    func seedOnlyRestorePreservesPeerBridgeUplinksAndDropsRetiredSeedOwnBridgeEvents() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                BridgeService.shared.resetForPanic()
                GatewayService.shared.resetForPanic()
                NostrRelayManager.clearPendingGiftWraps()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let torReady = FlagBox(false)
            let relayManager = makeIsolatedRelayManager(torIsReady: torReady)
            defer { relayManager.resetForPanicWipe() }

            let keychain = PreviewKeychainManager()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let favorites = FavoritesPersistenceService(keychain: keychain)
            let noiseKey = Curve25519.KeyAgreement.PrivateKey()
            let signingKey = Curve25519.Signing.PrivateKey()
            let sharedNostr = try NostrIdentity.generate()
            let fullReplacementNostr = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x91, count: 32)
            let seedB = Data(repeating: 0x92, count: 32)
            let seedC = Data(repeating: 0x93, count: 32)

            _ = keychain.saveIdentityKey(noiseKey.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signingKey.rawRepresentation, forKey: "ed25519SigningKey")
            _ = try idBridge.importNostrIdentity(sharedNostr, deviceSeed: seedA)

            let suite = "restore-seed-bridge-uplinks-\(UUID().uuidString)"
            let storage = try #require(UserDefaults(suiteName: suite))
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let conversations = ConversationStore()
            let transport = MockTransport()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            vm.nostrRelayManager = relayManager

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                favoritesService: favorites,
                nostrIdentityBridge: idBridge,
                nostrRelayManager: relayManager,
                hasLinkedDevicesProvider: { false }
            )

            let cell = "u4pruy"
            var relaysConnected = true
            var publishedBridgeEvents: [(event: NostrEvent, cell: String)] = []
            let bridge = BridgeService.shared
            bridge.resetForPanic()
            bridge.locationCell = { cell }
            bridge.relaysConnected = { relaysConnected }
            bridge.deriveIdentity = { targetCell in
                try idBridge.deriveIdentity(forGeohash: "bridge:\(targetCell)")
            }
            bridge.openSubscription = { _ in }
            bridge.closeSubscription = {}
            bridge.scheduleTimer = { _, _ in }
            bridge.publishToRelays = { event, targetCell, _ in
                publishedBridgeEvents.append((event, targetCell))
                let isPresence = event.kind == NostrProtocol.EventKind.geohashPresence.rawValue
                relayManager.sendEvent(
                    event,
                    to: ["wss://relay.damus.io"],
                    isolationContext: .nostrGeo(targetCell),
                    queueIfDisconnected: !isPresence
                )
            }
            bridge.setEnabled(true)

            // 1. While `relaysConnected == true` (e.g. DM relays connected) and `.nostrGeo(cell)` Tor pool
            // is still pending (`torReady == false`), accept one neighbor `.toBridge` deposit AND send one
            // own `bridgeOutgoing` message signed by `seedA`. Both enter `relayManager.messageQueue`.
            let peerSigner1 = try NostrIdentity.generate()
            let handedOffPeerDeposit = try NostrProtocol.createBridgeMeshEvent(
                content: "neighbor-bridge-handed-to-relay-queue",
                cell: cell,
                senderIdentity: peerSigner1,
                nickname: "Neighbor1",
                meshSenderID: "0102030405060708",
                meshTimestampMs: UInt64(Date().timeIntervalSince1970 * 1000)
            )
            let handedOffCarrier = try #require(
                NostrCarrierPacket(direction: .toBridge, geohash: cell, event: handedOffPeerDeposit)
            )
            bridge.handleMeshCarrier(
                handedOffCarrier,
                from: PeerID(str: "0102030405060708"),
                directedToUs: true
            )
            #expect(bridge.hasPublishedPeerCarriedUplink(eventID: handedOffPeerDeposit.id))

            bridge.bridgeOutgoing(
                content: "own-retired-seed-a-bridge-outgoing",
                senderPeerID: PeerID(str: "aabbccddeeff0011"),
                timestamp: Date()
            )
            let seedADerivedBridgePubkey = try idBridge.deriveIdentity(forGeohash: "bridge:\(cell)").publicKeyHex.lowercased()
            #expect(
                relayManager.messageQueue.contains(where: { $0.event.id == handedOffPeerDeposit.id })
            )
            #expect(
                relayManager.messageQueue.contains(where: { $0.event.pubkey.lowercased() == seedADerivedBridgePubkey })
            )

            // 2. Drop `relaysConnected = false` and accept a second neighbor `.toBridge` deposit offline
            // into `BridgeService.queuedUplinks`.
            relaysConnected = false
            let peerSigner2 = try NostrIdentity.generate()
            let offlinePeerDeposit = try NostrProtocol.createBridgeMeshEvent(
                content: "neighbor-bridge-queued-offline",
                cell: cell,
                senderIdentity: peerSigner2,
                nickname: "Neighbor2",
                meshSenderID: "1112131415161718",
                meshTimestampMs: UInt64(Date().timeIntervalSince1970 * 1000) + 1
            )
            let offlineCarrier = try #require(
                NostrCarrierPacket(direction: .toBridge, geohash: cell, event: offlinePeerDeposit)
            )
            bridge.handleMeshCarrier(
                offlineCarrier,
                from: PeerID(str: "1112131415161718"),
                directedToUs: true
            )
            #expect(bridge.queuedUplinks.map(\.event.id) == [offlinePeerDeposit.id])

            // 3. Perform a same-primary restore rotating ONLY `nostrDeviceSeed` (`seedA -> seedB`).
            let rotatedSeedPayload = IdentityBackupPayload(
                nickname: "samePrimarySeedRotate",
                noiseStaticPrivateKey: noiseKey.rawRepresentation,
                ed25519SigningPrivateKey: signingKey.rawRepresentation,
                nostrPrivateKey: sharedNostr.privateKey,
                nostrDeviceSeed: seedB,
                favorites: [],
                groups: []
            )
            let previous = try IdentityRecoveryKit.restore(
                payload: rotatedSeedPayload,
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previous)

            // Offline peer `.toBridge` deposit survived in `BridgeService.queuedUplinks`,
            // already-handed-off peer `.toBridge` deposit survived in `NostrRelayManager.messageQueue`,
            // AND our own retired-seed `bridgeOutgoing` event was dropped from `NostrRelayManager.messageQueue`.
            #expect(bridge.queuedUplinks.map(\.event.id) == [offlinePeerDeposit.id])
            #expect(relayManager.messageQueue.map(\.event.id) == [handedOffPeerDeposit.id])

            // When relays reconnect, the preserved offline peer `.toBridge` deposit flushes and publishes!
            publishedBridgeEvents.removeAll()
            relaysConnected = true
            bridge.flushQueuedUplinks()
            #expect(bridge.queuedUplinks.isEmpty)
            #expect(publishedBridgeEvents.map(\.event.id) == [offlinePeerDeposit.id])
            #expect(
                Set(relayManager.messageQueue.map(\.event.id))
                    == Set([handedOffPeerDeposit.id, offlinePeerDeposit.id])
            )

            // 4. Full primary identity replacement (`sharedNostr -> fullReplacementNostr`) still wipes
            // both `BridgeService.queuedUplinks` and `NostrRelayManager.messageQueue`.
            relaysConnected = false
            let peerSigner3 = try NostrIdentity.generate()
            let prePersonaChangeDeposit = try NostrProtocol.createBridgeMeshEvent(
                content: "wiped-on-full-persona-change",
                cell: cell,
                senderIdentity: peerSigner3,
                nickname: "Neighbor3",
                meshSenderID: "2122232425262728",
                meshTimestampMs: UInt64(Date().timeIntervalSince1970 * 1000) + 2
            )
            let prePersonaChangeCarrier = try #require(
                NostrCarrierPacket(direction: .toBridge, geohash: cell, event: prePersonaChangeDeposit)
            )
            bridge.handleMeshCarrier(
                prePersonaChangeCarrier,
                from: PeerID(str: "2122232425262728"),
                directedToUs: true
            )
            #expect(bridge.queuedUplinks.count == 1)

            _ = try idBridge.importNostrIdentity(fullReplacementNostr, deviceSeed: seedC)
            model.reloadIdentityAfterRestore(previousNostrIdentity: sharedNostr)

            #expect(bridge.queuedUplinks.isEmpty)
            #expect(!bridge.hasPublishedPeerCarriedUplink(eventID: handedOffPeerDeposit.id))
            #expect(!bridge.hasPublishedPeerCarriedUplink(eventID: offlinePeerDeposit.id))
            #expect(relayManager.messageQueue.isEmpty)
        }
    }
}

private final class PrekeySaveFailingKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let wrapped: KeychainManagerProtocol
    private let lock = NSLock()
    private var _failNextPrekeySave = false

    var failNextPrekeySave: Bool {
        get { lock.withLock { _failNextPrekeySave } }
        set { lock.withLock { _failNextPrekeySave = newValue } }
    }

    init(wrapped: KeychainManagerProtocol) {
        self.wrapped = wrapped
    }

    private func consumePrekeyFailure(forKey key: String) -> Bool {
        lock.withLock {
            guard _failNextPrekeySave, key == LocalPrekeyStore.keychainKey else { return false }
            _failNextPrekeySave = false
            return true
        }
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        if consumePrekeyFailure(forKey: key) { return false }
        return wrapped.saveIdentityKey(keyData, forKey: key)
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        if consumePrekeyFailure(forKey: key) { return .accessDenied }
        return wrapped.saveIdentityKeyWithResult(keyData, forKey: key)
    }

    func getIdentityKey(forKey key: String) -> Data? { wrapped.getIdentityKey(forKey: key) }
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult { wrapped.getIdentityKeyWithResult(forKey: key) }
    func deleteIdentityKey(forKey key: String) -> Bool { wrapped.deleteIdentityKey(forKey: key) }
    func deleteAllKeychainData() -> Bool { wrapped.deleteAllKeychainData() }
    func secureClear(_ data: inout Data) { wrapped.secureClear(&data) }
    func verifyIdentityKeyExists() -> Bool { wrapped.verifyIdentityKeyExists() }
    func save(key: String, data: Data, service: String, accessible: CFString?) {
        wrapped.save(key: key, data: data, service: service, accessible: accessible)
    }
    func load(key: String, service: String) -> Data? { wrapped.load(key: key, service: service) }
    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        wrapped.loadWithResult(key: key, service: service)
    }
    func delete(key: String, service: String) { wrapped.delete(key: key, service: service) }
    func deleteAll(service: String) { wrapped.deleteAll(service: service) }
}
