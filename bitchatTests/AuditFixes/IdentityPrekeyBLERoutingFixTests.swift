//
// IdentityPrekeyBLERoutingFixTests.swift
// bitchatTests
//
// Regression suite for the 6 verified Identity, Prekey, Tor/ATS, and BLE Mesh
// audit fixes:
// - H4 (#27-C-H3 + #24-M6 + #14-L2): Prekey sync on linking/restore, legacy
//   restore monotonic prekey regeneration + PrekeyBundleStore key-aware carry,
//   non-destructive prekey courier handover across sibling linked devices,
//   complete BLEService.reloadIdentityFromKeychain(), pending-vs-confirmed
//   device link offers, and restore state hygiene.
// - M2 (#14-M2): Refresh cachedGeohashIdentity and geoDmSubscriptionID on
//   identity restore and device linking.
// - M1 (#14-M1): Info.plist NSAppTransportSecurity .onion exception and bare
//   .onion default "ws" scheme in NostrRelaySettings.
// - M6 (#27-C-M4): TorURLSession.rebuild() immediately aborts in-flight tasks
//   via invalidateAndCancel().
// - M7 (#18-M1): Off-route BLE source-route flood-fallback returns
//   .allowFloodRelay instead of routing backward to route[0].
// - M9 (#18-M3): BLEFragmentAssemblyBuffer true first-wins chunk storage and
//   in-flight assembly preservation on .oversized subsequent/duplicate chunks.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import Tor
@testable import bitchat

@Suite("Audit Fixes: Identity, Prekeys, Tor/ATS & BLE Routing", .serialized)
struct IdentityPrekeyBLERoutingFixTests {

    // MARK: - Helpers

    private final class PacketTap: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [BitchatPacket] = []

        func record(_ packet: BitchatPacket) {
            lock.withLock { packets.append(packet) }
        }

        func clear() {
            lock.withLock { packets.removeAll() }
        }

        func first(ofType type: MessageType) -> BitchatPacket? {
            lock.withLock { packets.first { $0.type == type.rawValue } }
        }
    }

    private func makeBLEService(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge? = nil,
        identityManager: MockIdentityManager? = nil
    ) -> BLEService {
        let manager = identityManager ?? MockIdentityManager(keychain)
        let bridge = idBridge ?? NostrIdentityBridge(keychain: keychain)
        let service = BLEService(
            keychain: keychain,
            idBridge: bridge,
            identityManager: manager,
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        service.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
        return service
    }

    // MARK: - 1. [H4] Prekey Sync on Linking & Backup Restore + Legacy Regeneration

    @Test("DeviceLinkingService and IdentityRecoveryKit synchronize LocalPrekeyStore across linked devices and backups")
    @MainActor
    func deviceLinkingAndBackupRestoreSynchronizePrekeysAndOpenCourierEnvelopes() throws {
        let primaryKeychain = PreviewKeychainManager()
        let primaryBridge = NostrIdentityBridge(keychain: primaryKeychain)
        let primaryFavorites = FavoritesPersistenceService(keychain: primaryKeychain)
        let primaryGroups = GroupStore(keychain: primaryKeychain, persistsToDisk: false)

        // Seed primary identity via NoiseEncryptionService + NostrIdentityBridge.
        let primaryBLE = makeBLEService(keychain: primaryKeychain, idBridge: primaryBridge)
        _ = try primaryBridge.importNostrIdentity(try NostrIdentity.generate())

        let snapshot = try IdentityRecoveryKit.snapshotCurrentIdentity(
            nickname: "alice-primary",
            keychain: primaryKeychain,
            idBridge: primaryBridge,
            favorites: primaryFavorites,
            groupStore: primaryGroups
        )
        #expect(snapshot.prekeysV1 != nil)

        // 1. Primary creates a short-lived link offer: pending offer must NOT
        //    mark `hasLinkedDevices == true` or persist `linkedDevicesV1` (#14-L2).
        let primaryLinking = DeviceLinkingService(keychain: primaryKeychain)
        let offer = try primaryLinking.createLinkOffer(
            payload: snapshot,
            sourceDeviceName: "Alice iPhone",
            sourcePlatform: "iOS"
        )
        #expect(!primaryLinking.hasLinkedDevices)
        #expect(primaryLinking.hasPendingLinkOffer)
        #expect(primaryKeychain.getIdentityKey(forKey: DeviceLinkingService.linkedDevicesKey) == nil)

        // 2. Secondary opens the link offer, restores identity, and reloads BLE.
        let secondaryKeychain = PreviewKeychainManager()
        let secondaryBridge = NostrIdentityBridge(keychain: secondaryKeychain)
        let secondaryFavorites = FavoritesPersistenceService(keychain: secondaryKeychain)
        let secondaryGroups = GroupStore(keychain: secondaryKeychain, persistsToDisk: false)
        let secondaryLinking = DeviceLinkingService(keychain: secondaryKeychain)
        let secondaryBLE = makeBLEService(keychain: secondaryKeychain, idBridge: secondaryBridge)

        let (openedPayload, sourceDevice) = try secondaryLinking.openLinkCode(
            offer.codeURL.absoluteString,
            pin: offer.pin
        )
        #expect(openedPayload.prekeysV1 != nil)

        _ = try IdentityRecoveryKit.restore(
            payload: openedPayload,
            keychain: secondaryKeychain,
            idBridge: secondaryBridge,
            favorites: secondaryFavorites,
            groupStore: secondaryGroups
        )
        secondaryLinking.addLinkedDevice(sourceDevice)
        secondaryBLE.reloadIdentityFromKeychain()
        #expect(secondaryLinking.hasLinkedDevices)
        #expect(primaryLinking.confirmLinkOffer(id: sourceDevice.id))
        #expect(primaryLinking.hasLinkedDevices)

        // 3. Both primary and secondary must advertise the exact same prekeys
        //    so neither device clobbers the other's bundle on peers.
        let primaryBundle = try #require(primaryBLE.noiseService.currentPrekeyBundle())
        let secondaryBundle = try #require(secondaryBLE.noiseService.currentPrekeyBundle())
        #expect(primaryBundle.noiseStaticPublicKey == secondaryBundle.noiseStaticPublicKey)
        #expect(primaryBundle.prekeys == secondaryBundle.prekeys)

        // 4. A sender sealing a v2 prekey courier envelope to primary's bundle
        //    can be opened on the linked secondary device AND after backup restore.
        let senderKeychain = PreviewKeychainManager()
        let senderBLE = makeBLEService(keychain: senderKeychain)
        #expect(senderBLE.prekeyBundleStore.ingest(
            primaryBundle,
            signingPublicKey: primaryBLE.noiseSigningPublicKeyData()
        ))
        let envelope = try #require(senderBLE.sealBridgeCourierEnvelope(
            "synced-across-devices",
            messageID: "msg-linked-1",
            recipientNoiseKey: primaryBundle.noiseStaticPublicKey
        ))
        #expect(envelope.prekeyID != nil)
        #expect(secondaryBLE.openBridgedCourierEnvelope(envelope))

        // 5. Encrypted backup seal/open/restore also preserves `prekeysV1`.
        let backupString = try IdentityRecoveryKit.seal(
            payload: snapshot,
            passphrase: "correct-horse-battery-staple",
            iterations: 10_000
        )
        let decodedBackup = try IdentityRecoveryKit.open(
            encoded: backupString,
            passphrase: "correct-horse-battery-staple"
        )
        #expect(decodedBackup.prekeysV1 == snapshot.prekeysV1)

        let restoredKeychain = PreviewKeychainManager()
        let restoredBridge = NostrIdentityBridge(keychain: restoredKeychain)
        _ = try IdentityRecoveryKit.restore(
            payload: decodedBackup,
            keychain: restoredKeychain,
            idBridge: restoredBridge,
            favorites: FavoritesPersistenceService(keychain: restoredKeychain),
            groupStore: GroupStore(keychain: restoredKeychain, persistsToDisk: false)
        )
        let restoredBLE = makeBLEService(keychain: restoredKeychain, idBridge: restoredBridge)
        let envelope2 = try #require(senderBLE.sealBridgeCourierEnvelope(
            "synced-across-backup",
            messageID: "msg-backup-2",
            recipientNoiseKey: primaryBundle.noiseStaticPublicKey
        ))
        #expect(envelope2.prekeyID != nil)
        #expect(restoredBLE.openBridgedCourierEnvelope(envelope2))
    }

    @Test("Legacy backup without prekeys wipes stale prekeys, advances generatedAt, and PrekeyBundleStore resets usedIDs on rotated keys")
    @MainActor
    func legacyBackupWithoutPrekeysRegeneratesCleanlyAndWipesPreRestoreState() throws {
        let keychain = PreviewKeychainManager()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let favorites = FavoritesPersistenceService(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)

        // Pre-existing random device identity with stale prekeys, favorites, and groups.
        let oldBLE = makeBLEService(keychain: keychain, idBridge: bridge)
        _ = try bridge.importNostrIdentity(try NostrIdentity.generate())
        let staleBundle = try #require(oldBLE.noiseService.currentPrekeyBundle())
        let stalePrekey0Public = try #require(staleBundle.prekeys.first?.publicKey)

        let staleFriendKey = Data((1..<33).map(UInt8.init))
        favorites.addFavorite(peerNoisePublicKey: staleFriendKey, peerNickname: "StaleContact")
        let oldCreator = GroupMember(
            fingerprint: oldBLE.noiseStaticPublicKeyData().sha256Fingerprint(),
            signingKey: oldBLE.noiseSigningPublicKeyData(),
            nickname: "old-me"
        )
        _ = groupStore.createGroup(named: "StaleCrew", creator: oldCreator)
        #expect(favorites.favorites.count == 1)
        #expect(groupStore.groups.count == 1)

        // Construct a legacy backup (`prekeysV1 == nil`) for a DIFFERENT identity
        // whose old device had already published a bundle to a peer's PrekeyBundleStore.
        let restoredNoise = Curve25519.KeyAgreement.PrivateKey()
        let restoredSigning = Curve25519.Signing.PrivateKey()
        let restoredNostr = try NostrIdentity.generate()

        let peerBundleStore = PrekeyBundleStore(persistsToDisk: false)
        let priorPrekeys = (0..<3).map { idx in
            PrekeyBundle.Prekey(
                id: UInt32(idx),
                publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            )
        }
        let priorGeneratedAt = staleBundle.generatedAt &+ 50
        let priorBundle = PrekeyBundle(
            noiseStaticPublicKey: restoredNoise.publicKey.rawRepresentation,
            prekeys: priorPrekeys,
            generatedAt: priorGeneratedAt,
            signature: Data(count: PrekeyBundle.signatureLength)
        )
        #expect(peerBundleStore.ingest(priorBundle, signingPublicKey: restoredSigning.publicKey.rawRepresentation))
        // Spend all 3 IDs (0, 1, 2) from the prior bundle on the peer.
        for idx in 0..<3 {
            #expect(peerBundleStore.assignPrekey(
                messageID: "spent-\(idx)",
                recipientNoiseKey: restoredNoise.publicKey.rawRepresentation
            ) != nil)
        }
        #expect(!peerBundleStore.hasUsableBundle(for: restoredNoise.publicKey.rawRepresentation))

        let legacyPayload = IdentityBackupPayload(
            createdAt: Date(timeIntervalSince1970: Double(priorGeneratedAt) / 1000.0),
            nickname: "restored-user",
            noiseStaticPrivateKey: restoredNoise.rawRepresentation,
            ed25519SigningPrivateKey: restoredSigning.rawRepresentation,
            nostrPrivateKey: restoredNostr.privateKey,
            nostrDeviceSeed: Data(repeating: 0x77, count: 32),
            favorites: [],
            groups: [],
            prekeysV1: nil
        )

        _ = try IdentityRecoveryKit.restore(
            payload: legacyPayload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )

        // Pre-restore favorites and groups must be wiped when replacing a different identity.
        #expect(favorites.favorites.isEmpty)
        #expect(groupStore.groups.isEmpty)

        // Reload BLE and verify stale prekeys were wiped and regenerated with monotonic generatedAt.
        oldBLE.reloadIdentityFromKeychain()
        let regeneratedBundle = try #require(oldBLE.noiseService.currentPrekeyBundle())
        #expect(regeneratedBundle.noiseStaticPublicKey == restoredNoise.publicKey.rawRepresentation)
        #expect(regeneratedBundle.generatedAt > priorGeneratedAt)
        #expect(regeneratedBundle.prekeys.first?.publicKey != stalePrekey0Public)

        // Peer's PrekeyBundleStore accepts the newer bundle and does NOT carry over
        // `usedIDs` from the different pre-restore public keys at IDs 0..2.
        #expect(peerBundleStore.ingest(regeneratedBundle, signingPublicKey: restoredSigning.publicKey.rawRepresentation))
        let assignedAfterRestore = try #require(peerBundleStore.assignPrekey(
            messageID: "post-restore-msg",
            recipientNoiseKey: restoredNoise.publicKey.rawRepresentation
        ))
        #expect(assignedAfterRestore.id == 0)
        #expect(assignedAfterRestore.publicKey == regeneratedBundle.prekeys.first?.publicKey)
    }

    // MARK: - 2. [H4] Non-Destructive Prekey Courier Handover & Complete BLE Reload

    @Test("CourierStore retains prekey-sealed envelopes across links so a sibling device lacking a rotated prekey cannot destroy offline mail")
    func courierStoreRetainsPrekeySealedEnvelopeAcrossSiblingLinks() throws {
        var now = Date()
        let store = CourierStore(persistsToDisk: false, now: { now })

        // Device A and Device B share identity keys, then Device A rotates/mints a new prekey ID 42.
        let sharedKeychainA = PreviewKeychainManager()
        let deviceA = makeBLEService(keychain: sharedKeychainA)
        let sharedNoisePrivate = try #require(sharedKeychainA.getIdentityKey(forKey: "noiseStaticKey"))
        let sharedSigningPrivate = try #require(sharedKeychainA.getIdentityKey(forKey: "ed25519SigningKey"))

        let sharedKeychainB = PreviewKeychainManager()
        _ = sharedKeychainB.saveIdentityKey(sharedNoisePrivate, forKey: "noiseStaticKey")
        _ = sharedKeychainB.saveIdentityKey(sharedSigningPrivate, forKey: "ed25519SigningKey")
        // Give Device B an independent prekey store (simulating post-link divergence).
        let deviceB = makeBLEService(keychain: sharedKeychainB)
        _ = deviceB.noiseService.currentPrekeyBundle()

        // Mint a rotated prekey on Device A that Device B does not possess.
        let bundleA = try #require(deviceA.noiseService.currentPrekeyBundle())
        let sender = makeBLEService(keychain: PreviewKeychainManager())
        #expect(sender.prekeyBundleStore.ingest(bundleA, signingPublicKey: deviceA.noiseSigningPublicKeyData()))

        let prekeyEnvelope = try #require(sender.sealBridgeCourierEnvelope(
            "for-device-a-rotated-prekey",
            messageID: "sibling-safe-1",
            recipientNoiseKey: deviceA.noiseStaticPublicKeyData()
        ))
        #expect(prekeyEnvelope.prekeyID != nil)
        #expect(store.deposit(
            prekeyEnvelope.withCopies(4),
            from: sender.noiseStaticPublicKeyData(),
            tier: .favorite
        ))

        // 1. Courier encounters Device B first on link "c:device-b".
        var deliveredToB: [CourierEnvelope] = []
        let countB = store.handoverEnvelopes(
            for: deviceB.noiseStaticPublicKeyData(),
            linkKey: "c:device-b",
            prekeyRetentionCooldown: 600
        ) { env in
            deliveredToB.append(env)
            return true
        }
        #expect(countB == 1)
        #expect(deliveredToB.first?.copies == 1)
        // Device B lacks Device A's diverged prekey and fails to open:
        #expect(!deviceB.openBridgedCourierEnvelope(deliveredToB[0]))
        // Repeated handover on the SAME link within cooldown does not spam Device B:
        let repeatB = store.handoverEnvelopes(
            for: deviceB.noiseStaticPublicKeyData(),
            linkKey: "c:device-b",
            prekeyRetentionCooldown: 600
        ) { _ in true }
        #expect(repeatB == 0)
        // Crucially, the courier retained the durable prekey envelope!
        #expect(!store.isEmpty)

        // 2. Courier immediately encounters Device A on link "c:device-a" (even before cooldown lapses!).
        var deliveredToA: [CourierEnvelope] = []
        let countA = store.handoverEnvelopes(
            for: deviceA.noiseStaticPublicKeyData(),
            linkKey: "c:device-a",
            prekeyRetentionCooldown: 600
        ) { env in
            deliveredToA.append(env)
            return true
        }
        #expect(countA == 1)
        #expect(deviceA.openBridgedCourierEnvelope(deliveredToA[0]))

        // Advance past cooldown and verify static-sealed (v1) envelopes still retire destructively.
        now = now.addingTimeInterval(601)
        let staticSender = makeBLEService(keychain: PreviewKeychainManager())
        let staticEnvelope = try #require(staticSender.sealBridgeCourierEnvelope(
            "static-v1",
            messageID: "static-1",
            recipientNoiseKey: deviceA.noiseStaticPublicKeyData()
        ))
        #expect(staticEnvelope.prekeyID == nil)
        let staticStore = CourierStore(persistsToDisk: false, now: { now })
        #expect(staticStore.deposit(staticEnvelope, from: staticSender.noiseStaticPublicKeyData(), tier: .favorite))
        let staticHanded = staticStore.handoverEnvelopes(
            for: deviceA.noiseStaticPublicKeyData(),
            linkKey: "c:device-b",
            prekeyRetentionCooldown: 600
        ) { _ in true }
        #expect(staticHanded == 1)
        #expect(staticStore.isEmpty)
    }

    @Test("BLEService.reloadIdentityFromKeychain clears linkAuth, ingressLinks, privateMediaSessions, prekey throttle, force-announces, and refreshes BridgeCourierService")
    @MainActor
    func reloadIdentityFromKeychainResetsTransportStateAnnouncesAndRefreshesBridge() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = PreviewKeychainManager()
            let bridge = NostrIdentityBridge(keychain: keychain)
            let ble = makeBLEService(keychain: keychain, idBridge: bridge)
            let tap = PacketTap()
            ble._test_onOutboundPacket = tap.record

            let oldPeerID = ble.myPeerID
            let oldNoisePub = ble.noiseStaticPublicKeyData()

            // Seed pre-reload transport state: prekey throttle, linkAuth, ingressLinks, privateMediaSessions.
            ble.engine.sendPrekeyBundle()
            let firstBundleSent = await TestHelpers.waitUntil(
                { tap.first(ofType: .prekeyBundle) != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(firstBundleSent)

            let dummyPeer = PeerID(str: "1122334455667788")
            ble._test_markNoiseAuthenticatedCentral("central-1", to: dummyPeer)
            let dummyPacket = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: dummyPeer.routingData ?? Data(),
                recipientID: nil,
                timestamp: 123_456,
                payload: Data([0x01]),
                signature: nil,
                ttl: 3
            )
            #expect(ble._test_recordIngressIfNew(packet: dummyPacket, linkID: "central-1"))
            _ = ble.privateMediaSessions.beginAuthenticatedGeneration(
                for: dummyPeer,
                fingerprint: String(repeating: "a", count: 64),
                generation: UUID()
            )
            #expect(ble.privateMediaSessions.currentGeneration(for: dummyPeer) != nil)

            // Wire BridgeCourierService.shared temporarily to observe refresh().
            let bridgeCourier = BridgeCourierService.shared
            let savedBridgeEnabled = bridgeCourier.bridgeEnabled
            let savedRelaysConnected = bridgeCourier.relaysConnected
            let savedMyNoiseKey = bridgeCourier.myNoiseKey
            let savedLocalPeers = bridgeCourier.localVerifiedPeers
            let savedOpenSub = bridgeCourier.openSubscription
            let savedCloseSub = bridgeCourier.closeSubscription
            let savedScheduleTimer = bridgeCourier.scheduleTimer
            defer {
                bridgeCourier.bridgeEnabled = savedBridgeEnabled
                bridgeCourier.relaysConnected = savedRelaysConnected
                bridgeCourier.myNoiseKey = savedMyNoiseKey
                bridgeCourier.localVerifiedPeers = savedLocalPeers
                bridgeCourier.openSubscription = savedOpenSub
                bridgeCourier.closeSubscription = savedCloseSub
                bridgeCourier.scheduleTimer = savedScheduleTimer
                bridgeCourier.wipe()
            }

            bridgeCourier.bridgeEnabled = { true }
            bridgeCourier.relaysConnected = { true }
            bridgeCourier.myNoiseKey = { ble.noiseStaticPublicKeyData() }
            bridgeCourier.localVerifiedPeers = { [] }
            bridgeCourier.openSubscription = { _ in }
            bridgeCourier.closeSubscription = { _ in }
            bridgeCourier.scheduleTimer = { _, _ in }
            bridgeCourier.refresh()
            let oldTags = bridgeCourier.myTagsHex
            #expect(!oldTags.isEmpty)

            // Write a brand-new identity into `keychain` and reload live.
            let newNoise = Curve25519.KeyAgreement.PrivateKey()
            let newSigning = Curve25519.Signing.PrivateKey()
            let newNostr = try NostrIdentity.generate()
            _ = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "reloaded",
                    noiseStaticPrivateKey: newNoise.rawRepresentation,
                    ed25519SigningPrivateKey: newSigning.rawRepresentation,
                    nostrPrivateKey: newNostr.privateKey
                ),
                keychain: keychain,
                idBridge: bridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: GroupStore(keychain: keychain, persistsToDisk: false)
            )

            tap.clear()
            ble.reloadIdentityFromKeychain()

            let announcedAndBundled = await TestHelpers.waitUntil(
                { tap.first(ofType: .announce) != nil && tap.first(ofType: .prekeyBundle) != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(announcedAndBundled)
            #expect(ble.myPeerID != oldPeerID)
            #expect(ble.noiseStaticPublicKeyData() == newNoise.publicKey.rawRepresentation)
            #expect(ble.noiseStaticPublicKeyData() != oldNoisePub)

            // Verify linkAuth, ingressLinks, and privateMediaSessions were cleared.
            #expect(ble.privateMediaSessions.currentGeneration(for: dummyPeer) == nil)
            let authCleared = ble.onEngine {
                ble.engine.linkAuth.links(ownedBy: dummyPeer).isEmpty && ble.engine.ingressLinks.link(for: dummyPacket) == nil
            }
            #expect(authCleared)

            // Verify BridgeCourierService.shared.refresh() updated myTagsHex to the new Noise key.
            let expectedNewTags = Set(
                BridgeCourierService.watchedDays(around: Date()).map {
                    CourierEnvelope.recipientTag(noiseStaticKey: newNoise.publicKey.rawRepresentation, epochDay: $0)
                        .hexEncodedString()
                }
            )
            #expect(bridgeCourier.myTagsHex == expectedNewTags)
            #expect(bridgeCourier.myTagsHex != oldTags)
        }
    }

    // MARK: - 3. [M2 — #14-M2] Refresh cachedGeohashIdentity & geoDmSubscriptionID

    @Test("reloadIdentityAfterRestore clears cachedGeohashIdentity and resubscribes geoDmSubscriptionID under restored seed")
    @MainActor
    func reloadIdentityAfterRestoreRefreshesCachedGeohashIdentityAndGeoDMSubscription() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = TestEnvironment.scratchSuiteName("audit.geohash.reload")
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let keychain = MockKeychain()
            let bridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let transport = MockTransport()
            let locationManager = LocationChannelManager(storage: defaults)

            let seedA = Data(repeating: 0xA1, count: 32)
            let nostrA = try NostrIdentity.generate()
            _ = try bridge.importNostrIdentity(nostrA, deviceSeed: seedA)

            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: bridge,
                identityManager: identityManager,
                transport: transport,
                locationManager: locationManager,
                userDefaults: defaults,
                panicNetworkLifecycle: .noop
            )
            let conversationModel = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                hasLinkedDevicesProvider: { false }
            )

            let geohash = "9q8yyk"
            let channel = GeohashChannel(level: .neighborhood, geohash: geohash)
            viewModel.nostrCoordinator.subscriptions.switchLocationChannel(to: .location(channel))

            let preRestoreIdentity = try viewModel.deriveNostrIdentity(forGeohash: geohash)
            let preRestoreDmSub = try #require(viewModel.geoDmSubscriptionID)
            #expect(viewModel.cachedGeohashIdentity?.identity.publicKeyHex == preRestoreIdentity.publicKeyHex)

            // Restore a second identity with a distinct `nostrDeviceSeed` while remaining in `.location(channel)`.
            let seedB = Data(repeating: 0xB2, count: 32)
            let nostrB = try NostrIdentity.generate()
            let noiseB = Curve25519.KeyAgreement.PrivateKey()
            let signingB = Curve25519.Signing.PrivateKey()
            let previous = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "bob",
                    noiseStaticPrivateKey: noiseB.rawRepresentation,
                    ed25519SigningPrivateKey: signingB.rawRepresentation,
                    nostrPrivateKey: nostrB.privateKey,
                    nostrDeviceSeed: seedB
                ),
                keychain: keychain,
                idBridge: bridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: viewModel.groupStore
            )
            conversationModel.reloadIdentityAfterRestore(previousNostrIdentity: previous)

            let postRestoreIdentity = try viewModel.deriveNostrIdentity(forGeohash: geohash)
            let expectedSeedBGeoIdentity = try bridge.deriveIdentity(forGeohash: geohash)
            let postRestoreDmSub = try #require(viewModel.geoDmSubscriptionID)

            #expect(postRestoreIdentity.publicKeyHex == expectedSeedBGeoIdentity.publicKeyHex)
            #expect(postRestoreIdentity.publicKeyHex != preRestoreIdentity.publicKeyHex)
            #expect(viewModel.cachedGeohashIdentity?.identity.publicKeyHex == expectedSeedBGeoIdentity.publicKeyHex)
            #expect(postRestoreDmSub != preRestoreDmSub)

            // Also verify that when on `.mesh` with a warm `cachedGeohashIdentity`, reload clears it to nil.
            viewModel.nostrCoordinator.subscriptions.switchLocationChannel(to: .mesh)
            _ = try viewModel.deriveNostrIdentity(forGeohash: geohash)
            #expect(viewModel.cachedGeohashIdentity != nil)

            let seedC = Data(repeating: 0xC3, count: 32)
            let nostrC = try NostrIdentity.generate()
            _ = try bridge.importNostrIdentity(nostrC, deviceSeed: seedC)
            conversationModel.reloadIdentityAfterRestore(previousNostrIdentity: nostrB)
            #expect(viewModel.cachedGeohashIdentity == nil)
            let derivedAfterMeshReload = try viewModel.deriveNostrIdentity(forGeohash: geohash)
            #expect(derivedAfterMeshReload.publicKeyHex != postRestoreIdentity.publicKeyHex)
        }
    }

    // MARK: - 4. [M1 — #14-M1] .onion ATS Exception & Bare .onion Default Scheme

    @Test("Info.plist configures NSAppTransportSecurity exception exclusively for .onion and NostrRelaySettings defaults bare .onion to ws://")
    func onionATSExceptionAndBareOnionRelayNormalization() throws {
        // 1. Validate Info.plist ATS dictionary directly from repository root.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AuditFixes
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root
        let infoPlistURL = repoRoot.appendingPathComponent("bitchat/Info.plist")
        let plistData = try Data(contentsOf: infoPlistURL)
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
        )
        let ats = try #require(plist["NSAppTransportSecurity"] as? [String: Any])
        #expect(ats["NSAllowsArbitraryLoads"] == nil)
        let exceptionDomains = try #require(ats["NSExceptionDomains"] as? [String: Any])
        #expect(Array(exceptionDomains.keys) == ["onion"])
        let onionConfig = try #require(exceptionDomains["onion"] as? [String: Any])
        #expect(onionConfig["NSIncludesSubdomains"] as? Bool == true)
        #expect(onionConfig["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true)

        // 2. Validate NostrRelaySettings bare vs explicit .onion normalization & removal.
        let suiteName = TestEnvironment.scratchSuiteName("audit.onion.relays")
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let builtIn: Set<String> = ["wss://relay.damus.io"]

        let bareOnion = NostrRelaySettings.add(
            "  EXAMPLEONIONADDRESS234567.ONION:8080/nostr  ",
            builtIn: builtIn,
            in: defaults
        )
        #expect(bareOnion == .success("ws://exampleonionaddress234567.onion:8080/nostr"))

        // Explicit wss://.onion must remain untouched.
        let explicitWSSOnion = NostrRelaySettings.add(
            "wss://tlsenabledonion234567.onion",
            builtIn: builtIn,
            in: defaults
        )
        #expect(explicitWSSOnion == .success("wss://tlsenabledonion234567.onion"))

        // Clearnet path ending in `.onion` must still default to `wss://`, never `ws://`.
        let clearnetWithOnionPath = NostrRelaySettings.add(
            "relay.example.com/mirror.onion",
            builtIn: builtIn,
            in: defaults
        )
        #expect(clearnetWithOnionPath == .success("wss://relay.example.com/mirror.onion"))

        // Removing bare `.onion` matches the normalized `ws://` entry.
        NostrRelaySettings.remove("exampleonionaddress234567.onion:8080/nostr", in: defaults)
        #expect(NostrRelaySettings.customRelays(in: defaults) == [
            "wss://tlsenabledonion234567.onion",
            "wss://relay.example.com/mirror.onion"
        ])
    }

    // MARK: - 5. [M6 — #27-C-M4] TorURLSession.rebuild() Aborts In-Flight Tasks

    @Test("TorURLSession.rebuild() cancels active tasks immediately via invalidateAndCancel()")
    func torURLSessionRebuildImmediatelyCancelsTasks() async throws {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39051)
        manager.setProxyMode(useTor: false)
        let directSession = manager.session(for: .blossom)

        final class CancellationBox: @unchecked Sendable {
            let lock = NSLock()
            var error: Error?
        }
        let box = CancellationBox()
        let url = try #require(URL(string: "https://blossom.example.com/large-upload.bin"))

        // Create an uncompleted task on the session; `finishTasksAndInvalidate()`
        // leaves suspended/active tasks alive until completion, whereas
        // `invalidateAndCancel()` cancels them immediately with `NSURLErrorCancelled`.
        let task = directSession.dataTask(with: url) { _, _, err in
            box.lock.withLock { box.error = err }
        }

        manager.rebuild()

        let cancelled = await TestHelpers.waitUntil(
            { box.lock.withLock { box.error != nil } },
            timeout: TestConstants.settleTimeout
        )
        #expect(cancelled)
        let nsError = box.lock.withLock { box.error as NSError? }
        #expect(nsError?.domain == NSURLErrorDomain)
        #expect(nsError?.code == NSURLErrorCancelled)
        #expect(task.state == .completed || task.state == .canceling)
    }

    // MARK: - 6. [M7 — #18-M1] Off-Route BLE Source-Route Flood-Fallback

    @Test("Off-route BLE node receiving a flood-fallback source-routed packet allows flood relay instead of routing backward to route[0]")
    func offRouteNodeAllowsFloodRelayForForeignSourceRoutedPacket() {
        let origin = PeerID(str: "1111111111111111")
        let hop0 = PeerID(str: "2222222222222222")
        let brokenHop1 = PeerID(str: "3333333333333333")
        let offRouteNeighbor = PeerID(str: "4444444444444444")
        let destination = PeerID(str: "5555555555555555")

        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: origin.routingData ?? Data(),
            recipientID: destination.routingData,
            timestamp: 100,
            payload: Data([0xAA, 0xBB]),
            signature: nil,
            ttl: 5,
            route: [hop0.routingData ?? Data(), brokenHop1.routingData ?? Data()]
        )

        // Even though `offRouteNeighbor` is directly connected to `hop0` (`route[0]`),
        // `offRouteNeighbor` is NOT the packet's origin (`packet.senderID != offRouteNeighbor`),
        // so it must allow flood relay rather than unicasting back to `hop0`!
        let offRoutePlan = BLERouteForwardingPolicy.plan(
            for: packet,
            localPeerID: offRouteNeighbor,
            localRoutingData: offRouteNeighbor.routingData,
            routingPeer: PeerID.init(routingData:),
            isPeerConnected: { $0 == hop0 }
        )
        #expect(!offRoutePlan.shouldSuppressFloodRelay)
        #expect(offRoutePlan.forwardPacket == nil)
        #expect(offRoutePlan.nextHop == nil)

        // Contrast: the origin node itself (`local == origin`) still forwards to `route[0]`.
        let originPlan = BLERouteForwardingPolicy.plan(
            for: packet,
            localPeerID: origin,
            localRoutingData: origin.routingData,
            routingPeer: PeerID.init(routingData:),
            isPeerConnected: { $0 == hop0 }
        )
        #expect(originPlan.shouldSuppressFloodRelay)
        #expect(originPlan.nextHop == hop0)
        #expect(originPlan.forwardPacket?.ttl == 4)
    }

    // MARK: - 7. [M9 — #18-M3] BLE Fragment First-Wins Storage & Oversized Preservation

    @Test("BLEFragmentAssemblyBuffer enforces true first-wins chunk storage and preserves in-flight assemblies on oversized fragments")
    func bleFragmentAssemblyFirstWinsAndOversizedPreservation() throws {
        var buffer = BLEFragmentAssemblyBuffer()
        let fragmentID = Data(repeating: 0x7A, count: 8)
        let senderID = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let limit = PacketPayloadLimits.maxFrameBytes(forType: MessageType.message.rawValue)

        func makeHeader(index: UInt16, total: UInt16, data: Data) throws -> BLEFragmentHeader {
            var payload = Data()
            payload.append(fragmentID)
            payload.append(UInt8(index >> 8))
            payload.append(UInt8(index & 0xFF))
            payload.append(UInt8(total >> 8))
            payload.append(UInt8(total & 0xFF))
            payload.append(MessageType.message.rawValue)
            payload.append(data)
            let packet = BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: senderID,
                recipientID: nil,
                timestamp: 1_000,
                payload: payload,
                signature: nil,
                ttl: 3
            )
            return try #require(BLEFragmentHeader(packet: packet))
        }

        let honestChunk0 = Data(repeating: 0xAA, count: 64)
        let honestChunk1 = Data(repeating: 0xBB, count: 64)

        // 1. Start honest assembly with chunk 0.
        let r0 = buffer.append(try makeHeader(index: 0, total: 2, data: honestChunk0), maxInFlightAssemblies: 8)
        #expect(r0 == .stored(header: try makeHeader(index: 0, total: 2, data: honestChunk0), started: true))
        #expect(buffer.totalBufferedBytes == 64)

        // 2. Attacker injects conflicting duplicate chunk 0 (`0xFF`) — must NOT overwrite `0xAA`.
        let conflictingChunk0 = Data(repeating: 0xFF, count: 32)
        let rDup = buffer.append(try makeHeader(index: 0, total: 2, data: conflictingChunk0), maxInFlightAssemblies: 8)
        if case let .stored(_, started) = rDup {
            #expect(!started)
        } else {
            Issue.record("Expected duplicate chunk 0 to keep existing assembly stored")
        }
        #expect(buffer.totalBufferedBytes == 64)

        // 3. Attacker injects oversized duplicate chunk 0 (`limit + 1`) — must reject as .oversized WITHOUT evicting assembly.
        let oversizedDup0 = Data(repeating: 0xEE, count: limit + 1)
        let rOverDup = buffer.append(try makeHeader(index: 0, total: 2, data: oversizedDup0), maxInFlightAssemblies: 8)
        if case let .oversized(_, projected, reportedLimit) = rOverDup {
            #expect(projected == limit + 1)
            #expect(reportedLimit == limit)
        } else {
            Issue.record("Expected oversized duplicate chunk to return .oversized")
        }
        #expect(!buffer.isEmpty)
        #expect(buffer.totalBufferedBytes == 64)

        // 4. Attacker injects oversized subsequent chunk 1 (`limit - 64 + 1` -> `projectedSize = limit + 1`) — must NOT evict assembly.
        let oversizedChunk1 = Data(repeating: 0xDD, count: limit - 64 + 1)
        let rOverSub = buffer.append(try makeHeader(index: 1, total: 2, data: oversizedChunk1), maxInFlightAssemblies: 8)
        if case let .oversized(_, projected, reportedLimit) = rOverSub {
            #expect(projected == limit + 1)
            #expect(reportedLimit == limit)
        } else {
            Issue.record("Expected oversized subsequent chunk to return .oversized")
        }
        #expect(!buffer.isEmpty)
        #expect(buffer.totalBufferedBytes == 64)

        // 5. Honest chunk 1 arrives and completes with the untouched first-wins `honestChunk0 + honestChunk1` bytes!
        let rComplete = buffer.append(try makeHeader(index: 1, total: 2, data: honestChunk1), maxInFlightAssemblies: 8)
        if case let .complete(_, reassembled, started) = rComplete {
            #expect(!started)
            #expect(reassembled == honestChunk0 + honestChunk1)
        } else {
            Issue.record("Expected honest chunk 1 to complete preserved assembly with original chunk 0 bytes")
        }
        #expect(buffer.isEmpty)
        #expect(buffer.totalBufferedBytes == 0)
    }
}
