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
                encodedMessage: "[\"EVENT\",{}]",
                awaitingPools: [],
                awaitingConnectPools: [poolKey],
                deferredPools: [],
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
}
