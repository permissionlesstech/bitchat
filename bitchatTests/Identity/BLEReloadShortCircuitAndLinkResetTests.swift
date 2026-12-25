//
// BLEReloadShortCircuitAndLinkResetTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreBluetooth
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

@Suite("BLE Reload Short-Circuit & Link Reset Tests", .serialized)
@MainActor
struct BLEReloadShortCircuitAndLinkResetTests {

    private final class ReloadAwareTransport: Transport, @unchecked Sendable {
        weak var eventDelegate: TransportEventDelegate?
        weak var peerEventsDelegate: TransportPeerEventsDelegate?

        var myPeerID: PeerID = PeerID(str: "aa11bb22cc33dd44")
        var pendingIdentityChange = false
        private(set) var reloadCallCount = 0

        func startServices() {}
        func stopServices() {}
        func emergencyDisconnectAll() {}
        func isPeerReachable(_ peerID: PeerID) -> Bool { false }
        func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {}
        func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {}
        func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {}
        func sendDeliveryAck(for messageID: String, to peerID: PeerID) {}

        func hasPendingKeychainIdentityChange() -> Bool {
            pendingIdentityChange
        }

        func reloadIdentityFromKeychain() {
            reloadCallCount += 1
        }
    }

    @Test("Same-key reload short-circuits without tearing down established Noise sessions, link auth, or pending handshake queues")
    func sameKeyReloadPreservesEstablishedNoiseSessionsAndLinkState() throws {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "Alice").service
        let bob = mesh.addNode(nickname: "Bob").service
        mesh.connect(0, 1)
        mesh.announceAll()

        alice.triggerHandshake(with: bob.myPeerID)
        mesh.settleUntil {
            alice.canDeliverSecurely(to: bob.myPeerID)
                && bob.canDeliverSecurely(to: alice.myPeerID)
        }
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))
        #expect(bob.canDeliverSecurely(to: alice.myPeerID))

        let linkFromBob = mesh.linkUUID(from: 1, at: 0)
        #expect(alice._test_centralBinding(linkFromBob) == bob.myPeerID)
        #expect(alice._test_isNoiseAuthenticatedCentral(linkFromBob, for: bob.myPeerID))

        let carolPeer = PeerID(str: "cafebabecafebabe")
        alice._test_enqueuePendingNoisePayload(Data([0x01, 0x02, 0x03]), transferId: "tx-keep-1", for: carolPeer)
        #expect(alice._test_pendingTypedPayloadCount(for: carolPeer) == 1)

        let peerIDBefore = alice.myPeerID
        let staticBefore = alice.noiseStaticPublicKeyData()
        let signingBefore = alice.noiseSigningPublicKeyData()

        // Same-identity reload when Keychain keys match live keys byte-for-byte must be a no-op.
        alice.reloadIdentityFromKeychain()

        #expect(alice.myPeerID == peerIDBefore)
        #expect(alice.noiseStaticPublicKeyData() == staticBefore)
        #expect(alice.noiseSigningPublicKeyData() == signingBefore)
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))
        #expect(alice._test_centralBinding(linkFromBob) == bob.myPeerID)
        #expect(alice._test_isNoiseAuthenticatedCentral(linkFromBob, for: bob.myPeerID))
        #expect(alice._test_pendingTypedPayloadCount(for: carolPeer) == 1)
        #expect((try? alice._test_makeEncryptedNoisePacket(Data([0xAA, 0xBB]), to: bob.myPeerID)) != nil)
    }

    @Test("Locked Keychain reload preserves live BLE keys without minting ephemeral keys or triggering a delayed wipe, while ephemeral-boot keys recover on unlock")
    func lockedKeychainReloadFailsSafeAndEphemeralBootRecoversOnUnlock() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            // Part A: Persisted BLEService encounters `.deviceLocked` during reload.
            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let identityA = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

            let peerKeychain = MockKeychain()
            let peerBLE = BLEService(
                keychain: peerKeychain,
                idBridge: NostrIdentityBridge(keychain: peerKeychain),
                identityManager: MockIdentityManager(peerKeychain),
                initializeBluetoothManagers: false
            )
            let msg1 = try ble._test_noiseInitiateHandshake(with: peerBLE.myPeerID)
            let msg2 = try #require(try peerBLE._test_noiseProcessHandshakeMessage(from: ble.myPeerID, message: msg1))
            let msg3 = try #require(try ble._test_noiseProcessHandshakeMessage(from: peerBLE.myPeerID, message: msg2))
            _ = try peerBLE._test_noiseProcessHandshakeMessage(from: ble.myPeerID, message: msg3)
            #expect(ble.canDeliverSecurely(to: peerBLE.myPeerID))

            let originalPeerID = ble.myPeerID
            let originalStatic = ble.noiseStaticPublicKeyData()
            let originalSigning = ble.noiseSigningPublicKeyData()

            let conversations = ConversationStore()
            let suite = "ble-reload-locked-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: ble,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicNetworkLifecycle: .noop
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let dmPeer = PeerID(str: "0011223344556677")
            _ = conversations.append(
                BitchatMessage(id: "locked-keep-1", sender: "Bob", content: "keep me", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: dmPeer),
                to: .directPeer(dmPeer)
            )

            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedGenericReadError = .deviceLocked
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(ble.myPeerID == originalPeerID)
            #expect(ble.noiseStaticPublicKeyData() == originalStatic)
            #expect(ble.noiseSigningPublicKeyData() == originalSigning)
            #expect(ble.canDeliverSecurely(to: peerBLE.myPeerID))
            #expect(conversations.conversationsByID[.directPeer(dmPeer)]?.messages.count == 1)

            // Unlock Keychain and reload again: must NOT see a mismatch against an ephemeral key or wipe chats!
            keychain.simulatedReadError = nil
            keychain.simulatedGenericReadError = nil
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(ble.myPeerID == originalPeerID)
            #expect(ble.noiseStaticPublicKeyData() == originalStatic)
            #expect(ble.noiseSigningPublicKeyData() == originalSigning)
            #expect(ble.canDeliverSecurely(to: peerBLE.myPeerID))
            #expect(conversations.conversationsByID[.directPeer(dmPeer)]?.messages.count == 1)

            // Part B: BLEService constructed while `.deviceLocked` (ephemeral fallback keys)
            // adopts persisted Keychain keys (or persists newly generated ones) once unlocked.
            let coldKeychain = MockKeychain()
            let persistedStatic = Curve25519.KeyAgreement.PrivateKey()
            let persistedSigning = Curve25519.Signing.PrivateKey()
            _ = coldKeychain.saveIdentityKey(persistedStatic.rawRepresentation, forKey: "noiseStaticKey")
            _ = coldKeychain.saveIdentityKey(persistedSigning.rawRepresentation, forKey: "ed25519SigningKey")

            coldKeychain.simulatedReadError = .deviceLocked
            let coldBLE = BLEService(
                keychain: coldKeychain,
                idBridge: NostrIdentityBridge(keychain: coldKeychain),
                identityManager: MockIdentityManager(coldKeychain),
                initializeBluetoothManagers: false
            )
            #expect(coldBLE.noiseStaticPublicKeyData() != persistedStatic.publicKey.rawRepresentation)

            coldKeychain.simulatedReadError = nil
            coldBLE.reloadIdentityFromKeychain()
            #expect(coldBLE.noiseStaticPublicKeyData() == persistedStatic.publicKey.rawRepresentation)
            #expect(coldBLE.noiseSigningPublicKeyData() == persistedSigning.publicKey.rawRepresentation)
            #expect(coldBLE.myPeerID == PeerID(publicKey: persistedStatic.publicKey.rawRepresentation))

            // Also verify empty Keychain locked at boot persists durable keys once unlocked + reloaded.
            let emptyLockedKeychain = MockKeychain()
            emptyLockedKeychain.simulatedReadError = .deviceLocked
            let emptyBootBLE = BLEService(
                keychain: emptyLockedKeychain,
                idBridge: NostrIdentityBridge(keychain: emptyLockedKeychain),
                identityManager: MockIdentityManager(emptyLockedKeychain),
                initializeBluetoothManagers: false
            )
            emptyLockedKeychain.simulatedReadError = nil
            #expect(emptyLockedKeychain.getIdentityKey(forKey: "noiseStaticKey") == nil)
            emptyBootBLE.reloadIdentityFromKeychain()
            #expect(emptyLockedKeychain.getIdentityKey(forKey: "noiseStaticKey") != nil)
            #expect(emptyLockedKeychain.getIdentityKey(forKey: "ed25519SigningKey") != nil)
        }
    }

    @Test("Actual BLE key rotation flushes BLE write/notification/inbound buffers, clears link bindings and peer registry, and swaps identity without spinning up disabled CoreBluetooth")
    func actualKeyRotationFlushesBLEQueuesClearsLinksAndSwapsIdentity() throws {
        let aliceKeychain = MockKeychain()
        let bobKeychain = MockKeychain()
        let aliceScheduler = BLEEngineManualScheduler()
        let bobScheduler = BLEEngineManualScheduler()

        let alice = BLEService(
            keychain: aliceKeychain,
            idBridge: NostrIdentityBridge(keychain: aliceKeychain),
            identityManager: MockIdentityManager(aliceKeychain),
            initializeBluetoothManagers: false,
            engineScheduler: aliceScheduler
        )
        let bob = BLEService(
            keychain: bobKeychain,
            idBridge: NostrIdentityBridge(keychain: bobKeychain),
            identityManager: MockIdentityManager(bobKeychain),
            initializeBluetoothManagers: false,
            engineScheduler: bobScheduler
        )

        let linkUUID = "CENTRAL-BOB-1"
        alice._test_seedConnectedPeer(
            bob.myPeerID,
            nickname: "Bob",
            noisePublicKey: bob.noiseStaticPublicKeyData()
        )
        alice._test_bindCentral(linkUUID, to: bob.myPeerID)
        let msg1 = try alice._test_noiseInitiateHandshake(with: bob.myPeerID)
        let msg2 = try #require(try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: msg1))
        let msg3 = try #require(try alice._test_noiseProcessHandshakeMessage(from: bob.myPeerID, message: msg2))
        _ = try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: msg3)
        alice._test_markNoiseAuthenticatedCentral(linkUUID, to: bob.myPeerID)

        let dedupPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: bob.myPeerID.routingData ?? Data(repeating: 0x01, count: 8),
            recipientID: nil,
            timestamp: 123_456,
            payload: Data([0x10, 0x20]),
            signature: nil,
            ttl: 3
        )
        #expect(alice._test_recordIngressIfNew(packet: dedupPacket, linkID: linkUUID))
        #expect(!alice._test_recordIngressIfNew(packet: dedupPacket, linkID: linkUUID))

        // Seed bleQueue outbound writes, pending notifications, and partial inbound write chunks.
        alice.bleQueue.sync {
            _ = alice.linkLayer.pendingPeripheralWrites.enqueue(
                data: Data([0xDE, 0xAD]),
                for: "PERIPH-OLD-1",
                priority: .high,
                capBytes: 4096
            )
            _ = alice.linkLayer.pendingNotifications.enqueue(
                data: Data([0xBE, 0xEF]),
                targets: nil,
                capCount: 64
            )
            _ = alice.linkLayer.pendingWriteBuffers.append(
                chunks: [BLEInboundWriteChunk(offset: 0, data: Data([0x01]))],
                for: linkUUID,
                capBytes: 4096
            )
        }
        #expect(!alice._test_knownPeerIDs().isEmpty)
        #expect(alice._test_centralBinding(linkUUID) == bob.myPeerID)
        #expect(alice._test_isNoiseAuthenticatedCentral(linkUUID, for: bob.myPeerID))
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))

        // Rotate noiseStaticKey in Keychain to a restored persona.
        let newStatic = Curve25519.KeyAgreement.PrivateKey()
        _ = aliceKeychain.saveIdentityKey(newStatic.rawRepresentation, forKey: "noiseStaticKey")

        alice.reloadIdentityFromKeychain()

        #expect(alice.noiseStaticPublicKeyData() == newStatic.publicKey.rawRepresentation)
        #expect(alice.myPeerID == PeerID(publicKey: newStatic.publicKey.rawRepresentation))
        #expect(!alice.canDeliverSecurely(to: bob.myPeerID))
        #expect(alice._test_centralBinding(linkUUID) == nil)
        #expect(!alice._test_isNoiseAuthenticatedCentral(linkUUID, for: bob.myPeerID))
        #expect(alice._test_knownPeerIDs().isEmpty)

        let buffersFlushed = alice.bleQueue.sync {
            alice.linkLayer.pendingPeripheralWrites.isEmpty
                && alice.linkLayer.pendingNotifications.isEmpty
                && !alice.linkLayer.linkStateStore.hasActiveLinks
        }
        #expect(buffersFlushed)

        // Partial inbound chunk from `linkUUID` must also have been flushed (appending offset 1 without offset 0 won't inherit stale byte 0x01).
        let postFlushAccumulated = alice.bleQueue.sync { () -> Int in
            let res = alice.linkLayer.pendingWriteBuffers.append(
                chunks: [BLEInboundWriteChunk(offset: 0, data: Data([0x02]))],
                for: linkUUID,
                capBytes: 4096
            )
            if case .waiting(let meta) = res { return meta.accumulatedBytes }
            return -1
        }
        #expect(postFlushAccumulated == 1)
        #expect(alice.linkLayer.centralManager == nil)
        #expect(alice.linkLayer.peripheralManager == nil)
    }

    /// The settings screen starts a reload on the main thread after a restore,
    /// and CoreBluetooth can block the Bluetooth queue for 10 seconds or more.
    @Test("A key change returns while the Bluetooth queue is blocked, and the link reset runs when the queue is free")
    func keyChangeDoesNotWaitForABlockedBluetoothQueue() {
        let keychain = MockKeychain()
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false,
            engineScheduler: BLEEngineManualScheduler()
        )
        let blocked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        ble.bleQueue.async {
            _ = ble.linkLayer.pendingPeripheralWrites.enqueue(
                data: Data([0xDE, 0xAD]),
                for: "PERIPH-OLD-1",
                priority: .high,
                capBytes: 4096
            )
            blocked.signal()
            release.wait()
        }
        blocked.wait()

        let newKey = Curve25519.KeyAgreement.PrivateKey()
        _ = keychain.saveIdentityKey(newKey.rawRepresentation, forKey: "noiseStaticKey")
        let reloaded = DispatchSemaphore(value: 0)
        Thread {
            ble.reloadIdentityFromKeychain()
            reloaded.signal()
        }.start()
        #expect(reloaded.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
        release.signal()

        #expect(ble.noiseStaticPublicKeyData() == newKey.publicKey.rawRepresentation)
        #expect(ble.bleQueue.sync { ble.linkLayer.pendingPeripheralWrites.isEmpty })
    }

    @Test("PrivateConversationModel drives identity change detection and reload through Transport seam without BLEService downcast or CryptoKit import")
    func privateConversationModelUsesTransportProtocolSeamWithoutBLEServiceDowncast() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let transport = ReloadAwareTransport()
            transport.pendingIdentityChange = true

            let conversations = ConversationStore()
            let suite = "transport-seam-\(UUID().uuidString)"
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

            let peer = PeerID(str: "1234567890abcdef")
            _ = conversations.append(
                BitchatMessage(id: "seam-wipe-1", sender: "Peer", content: "old persona", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer),
                to: .directPeer(peer)
            )
            #expect(conversations.conversationsByID[.directPeer(peer)]?.messages.count == 1)

            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(transport.reloadCallCount == 1)
            #expect(conversations.conversationsByID[.directPeer(peer)] == nil)

            // Source-level seam check: PrivateConversationModels.swift must not downcast to BLEService or import CryptoKit.
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let modelSource = try String(
                contentsOf: repoRoot.appendingPathComponent("bitchat/App/PrivateConversationModels.swift"),
                encoding: .utf8
            )
            #expect(!modelSource.contains("as? BLEService"))
            #expect(!modelSource.contains("import CryptoKit"))
        }
    }

    @Test("Same-key reload refreshes restored prekeys, decrypts mail sealed to imported prekeys without overwriting Keychain, and force-republishes the updated bundle while preserving Noise sessions")
    func sameKeyReloadRefreshesRestoredPrekeysAndRepublishesBundleWhilePreservingNoiseSession() throws {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "Alice").service
        let bob = mesh.addNode(nickname: "Bob").service
        mesh.connect(0, 1)
        mesh.announceAll()

        alice.triggerHandshake(with: bob.myPeerID)
        mesh.settleUntil {
            alice.canDeliverSecurely(to: bob.myPeerID)
                && bob.canDeliverSecurely(to: alice.myPeerID)
        }
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))

        // Warm Alice's in-memory LocalPrekeyStore cache and stamp `lastPrekeyBundleSentAt` so unforced broadcasts would be throttled.
        let initialBundle = try #require(alice.onEngine { alice.noiseService.currentPrekeyBundle() })
        let initialPrekeyPubs = Set(initialBundle.prekeys.map(\.publicKey))
        alice.onEngine {
            alice.engine.lastPrekeyBundleSentAt = Date()
        }

        // Simulate a same-identity backup restore or device link replacing `prekeysV1` in Keychain while static + signing keys stay unchanged.
        let donorKeychain = MockKeychain()
        let donorStore = LocalPrekeyStore(
            keychain: donorKeychain,
            now: { Date().addingTimeInterval(5) }
        )
        let donorSerialized = try #require(donorStore.exportSerialized(mintIfNeeded: true))
        let targetStore = LocalPrekeyStore(keychain: alice.keychain)
        #expect(targetStore.importSerialized(donorSerialized))
        let importedPrekeys = donorStore.currentBundlePrekeys().prekeys
        let importedFirst = try #require(importedPrekeys.first)
        #expect(!initialPrekeyPubs.contains(importedFirst.publicKey))

        // Before `reloadIdentityFromKeychain()`, Alice's live `noiseService` still caches the pre-restore prekey set.
        let bundleCountBeforeReload = mesh.emittedPackets(from: 0).filter { $0.type == MessageType.prekeyBundle.rawValue }.count

        alice.reloadIdentityFromKeychain()
        mesh.pump()

        // 1. Established Noise session with Bob is preserved untouched.
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))

        // 2. Updated prekey bundle was force-republished despite the prior rebroadcast throttle.
        let emittedBundlesAfter = mesh.emittedPackets(from: 0).filter { $0.type == MessageType.prekeyBundle.rawValue }
        #expect(emittedBundlesAfter.count == bundleCountBeforeReload + 1)
        let latestBundlePacket = try #require(emittedBundlesAfter.last)
        let publishedBundle = try #require(PrekeyBundle.decode(latestBundlePacket.payload))
        #expect(Set(publishedBundle.prekeys.map(\.publicKey)) == Set(importedPrekeys.map(\.publicKey)))

        // 3. Mail sealed to the newly imported prekey opens cleanly and consuming it persists the imported set (not the stale pre-restore cache).
        let carolNoise = NoiseEncryptionService(keychain: MockKeychain())
        let secret = Data("restored-prekey-mail".utf8)
        let sealed = try carolNoise.sealPrekeyPayload(
            secret,
            recipientPrekey: importedFirst,
            recipientStaticKey: alice.noiseService.getStaticPublicKeyData()
        )
        let openedResult: Result<(payload: Data, senderStaticKey: Data, consumedPrekey: Bool), Error> = alice.onEngine {
            Result { try alice.noiseService.openPrekeyPayload(sealed, prekeyID: importedFirst.id) }
        }
        let opened = try openedResult.get()
        #expect(opened.payload == secret)
        #expect(opened.consumedPrekey)

        let reloadedVerifier = LocalPrekeyStore(keychain: alice.keychain)
        let remainingPubs = Set(reloadedVerifier.currentBundlePrekeys().prekeys.map(\.publicKey))
        #expect(!remainingPubs.contains(importedFirst.publicKey))
        #expect(remainingPubs.isSubset(of: Set(importedPrekeys.map(\.publicKey))))
    }

    @Test("Key rotation preserves active central subscriptions when peripheral characteristic is published while clearing old bindings and delivering the forced rotation announce")
    func keyRotationPreservesActiveCentralSubscriptionsAndDeliversForcedRotationAnnounce() throws {
        #expect(
            BLELinkLayer.shouldPreserveSubscribedCentralsOnIdentityReload(
                hasPublishedCharacteristic: true,
                isPanicSuspended: false
            )
        )
        #expect(
            !BLELinkLayer.shouldPreserveSubscribedCentralsOnIdentityReload(
                hasPublishedCharacteristic: false,
                isPanicSuspended: false
            )
        )
        #expect(
            !BLELinkLayer.shouldPreserveSubscribedCentralsOnIdentityReload(
                hasPublishedCharacteristic: true,
                isPanicSuspended: true
            )
        )

        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "Alice").service
        let bob = mesh.addNode(nickname: "Bob").service
        mesh.connect(0, 1)
        mesh.announceAll()

        let oldAlicePeerID = alice.myPeerID
        let centralLinkFromBob = mesh.linkUUID(from: 1, at: 0)
        #expect(alice._test_centralBinding(centralLinkFromBob) == bob.myPeerID)
        #expect(bob._test_knownPeerIDs().contains(oldAlicePeerID))

        // Publish Alice's peripheral characteristic on `bleQueue` before rotating keys.
        let publishedCharacteristic = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLELinkLayer.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLELinkLayer.peripheralCharacteristicPermissions
        )
        alice.bleQueue.sync {
            alice.linkLayer.characteristic = publishedCharacteristic
        }

        let newStatic = Curve25519.KeyAgreement.PrivateKey()
        let newAlicePeerID = PeerID(publicKey: newStatic.publicKey.rawRepresentation)
        _ = alice.keychain.saveIdentityKey(newStatic.rawRepresentation, forKey: "noiseStaticKey")

        alice.reloadIdentityFromKeychain()
        mesh.pump()

        // Alice cleared her pre-rotation identity binding for the central link while keeping her characteristic published,
        // and Bob immediately received Alice's forced rotation announce under her new PeerID without writing first.
        #expect(alice.myPeerID == newAlicePeerID)
        #expect(alice._test_centralBinding(centralLinkFromBob) == nil)
        #expect(alice.bleQueue.sync { alice.linkLayer.characteristic === publishedCharacteristic })
        #expect(bob._test_knownPeerIDs().contains(newAlicePeerID))
    }

    // MARK: - Events that wait for the main actor during a reload

    enum KeyChange: CaseIterable, Sendable {
        case none
        case staticKey
        case signingKey
    }

    /// Records what reaches the app. The BLE engine sends each event through
    /// a main-actor task, so an event waits there while a restore runs.
    private final class EventRecorder: SynchronousMessageTransportEventDelegate {
        private(set) var texts: [String] = []
        private(set) var bluetoothStates: [CBManagerState] = []

        func didReceiveTransportEvent(_ event: TransportEvent) {
            switch event {
            case .noisePayloadReceived(_, .privateMessage, let payload, _):
                texts.append(PrivateMessagePacket.decode(from: payload)?.content ?? "undecodable")
            case .bluetoothStateUpdated(let state):
                bluetoothStates.append(state)
            default:
                break
            }
        }

        func didReceiveTransportMessageSynchronously(_ message: BitchatMessage) -> Bool {
            texts.append(message.content)
            return true
        }
    }

    private func message(_ content: String) -> BitchatMessage {
        BitchatMessage(
            sender: "Bob",
            content: content,
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "1122334455667788")
        )
    }

    @Test("Messages decrypted for the old identity never reach the app after a key change", arguments: KeyChange.allCases)
    func reloadDropsWaitingMessagesOnlyWhenKeysChange(keyChange: KeyChange) async throws {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "Alice").service
        let bob = mesh.addNode(nickname: "Bob").service
        mesh.connect(0, 1)
        mesh.announceAll()
        alice.triggerHandshake(with: bob.myPeerID)
        mesh.settleUntil {
            alice.canDeliverSecurely(to: bob.myPeerID)
                && bob.canDeliverSecurely(to: alice.myPeerID)
        }
        let recorder = EventRecorder()
        alice.eventDelegate = recorder

        // Nothing below suspends until the reload is done. So Alice decrypts
        // the message, but its delivery task still waits for the main actor.
        bob.sendPrivateMessage("direct message", to: alice.myPeerID, recipientNickname: "Alice", messageID: "waiting-dm")
        mesh.pump()
        let acknowledged = LockedFlag()
        alice._test_emitTransportEvent(
            .messageReceived(message("file message")),
            completion: { acknowledged.set() },
            finalization: { _ in }
        )
        alice._test_emitTransportEvent(.bluetoothStateUpdated(.poweredOn))
        #expect(recorder.texts.isEmpty)

        switch keyChange {
        case .none:
            break
        case .staticKey:
            _ = alice.keychain.saveIdentityKey(Curve25519.KeyAgreement.PrivateKey().rawRepresentation, forKey: "noiseStaticKey")
        case .signingKey:
            _ = alice.keychain.saveIdentityKey(Curve25519.Signing.PrivateKey().rawRepresentation, forKey: "ed25519SigningKey")
        }
        alice.reloadIdentityFromKeychain()
        alice._test_emitTransportEvent(.messageReceived(message("after reload")))

        #expect(await TestHelpers.waitUntil({ recorder.texts.contains("after reload") }))
        let waiting = keyChange == .none ? ["direct message", "file message"] : []
        #expect(recorder.texts == waiting + ["after reload"])
        #expect(acknowledged.isSet == (keyChange == .none))
        // The radio state does not belong to an identity.
        #expect(recorder.bluetoothStates == [.poweredOn])
    }

    @Test("Messages that wait while the locked-boot temporary keys give way to the saved keys still reach the app")
    func reloadKeepsWaitingMessagesWhenTemporaryKeysAreReplaced() async {
        let keychain = MockKeychain()
        _ = keychain.saveIdentityKey(Curve25519.KeyAgreement.PrivateKey().rawRepresentation, forKey: "noiseStaticKey")
        _ = keychain.saveIdentityKey(Curve25519.Signing.PrivateKey().rawRepresentation, forKey: "ed25519SigningKey")
        keychain.simulatedReadError = .deviceLocked
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        let recorder = EventRecorder()
        ble.eventDelegate = recorder
        let temporaryKey = ble.noiseStaticPublicKeyData()

        ble._test_emitTransportEvent(.messageReceived(message("during lock")))
        keychain.simulatedReadError = nil
        ble.reloadIdentityFromKeychain()
        #expect(ble.noiseStaticPublicKeyData() != temporaryKey)

        #expect(await TestHelpers.waitUntil({ !recorder.texts.isEmpty }))
        #expect(recorder.texts == ["during lock"])
    }
}

private final class LockedFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    var isSet: Bool { state.withLock { $0 } }

    func set() {
        state.withLock { $0 = true }
    }
}
