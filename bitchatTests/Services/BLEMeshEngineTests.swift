//
// BLEMeshEngineTests.swift
// bitchatTests
//
// Focused unit tests for the Wave 5 `BLEMeshEngine` ↔ `BLELinkLayer` boundary:
// `handleLinkEvent(_:) -> [BLELinkEffect]` effect collection and link-lifecycle
// isolation.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
@preconcurrency import CoreBluetooth
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import bitchat

@Suite("BLEMeshEngine Link Event & Effect Tests")
struct BLEMeshEngineTests {

    private func makeService() -> BLEService {
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        return BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
    }

    @Test("handleLinkEvent processes frameDecoded announces and retires bindings on centralLinkEnded")
    func handleLinkEventFrameDecodedAndCentralLinkEnded() throws {
        let receiver = makeService()
        let sender = makeService()
        sender.setNickname("Sender")

        let announcePayload = try #require(AnnouncementPacket(
            nickname: "Sender",
            noisePublicKey: sender.noiseStaticPublicKeyData(),
            signingPublicKey: sender.noiseSigningPublicKeyData(),
            directNeighbors: nil
        ).encode())
        let unsignedAnnounce = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: announcePayload,
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        let signedAnnounce = sender.signPacketForBroadcast(unsignedAnnounce)
        let centralUUID = "central-engine-direct-1"

        let decodeEffects = receiver.engine.onEngine {
            receiver.engine.handleLinkEvent(
                .frameDecoded(signedAnnounce, link: .central(centralUUID), linkDescription: "test-central")
            )
        }
        // Headless test has no live physical links, so no physical writes are emitted.
        #expect(decodeEffects.isEmpty)
        #expect(receiver._test_centralBinding(centralUUID) == sender.myPeerID)
        #expect(receiver.isPeerConnected(sender.myPeerID))

        let disconnectEffects = receiver.engine.onEngine {
            receiver.engine.handleLinkEvent(.centralLinkEnded(centralUUID: centralUUID))
        }
        #expect(disconnectEffects.isEmpty)
        #expect(receiver._test_centralBinding(centralUUID) == nil)
        #expect(!receiver.isPeerConnected(sender.myPeerID))
    }

    #if os(iOS)
    @Test("a frame that arrives in the background returns the wake maintenance effect")
    func backgroundFrameReturnsWakeMaintenanceEffect() throws {
        let receiver = makeService()
        let sender = makeService()

        let announcePayload = try #require(AnnouncementPacket(
            nickname: "Sender",
            noisePublicKey: sender.noiseStaticPublicKeyData(),
            signingPublicKey: sender.noiseSigningPublicKeyData(),
            directNeighbors: nil
        ).encode())
        let announce = sender.signPacketForBroadcast(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: announcePayload,
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        ))

        receiver.engine.isAppActive = false
        let effects = receiver.engine.onEngine {
            receiver.engine.handleLinkEvent(
                .frameDecoded(announce, link: .central("central-background-1"), linkDescription: "test-central")
            )
        }

        let wakeEffects = effects.filter { effect in
            if case .performBackgroundWakeMaintenanceIfStale = effect { return true }
            return false
        }
        #expect(wakeEffects.count == 1)
        #expect(effects.count == 1)
    }
    #endif

    @Test("withEffectCollection captures synchronous BLELinkEffects emitted during an engine turn")
    func withEffectCollectionCapturesEmittedEffectsInOrder() {
        let service = makeService()
        let pauseToken = UUID()

        let effects = service.engine.onEngine {
            service.engine.withEffectCollection {
                service.engine.emitEffect(.beginFragmentScanPause(token: pauseToken, duration: 5.0))
                service.engine.emitEffect(.retireRedundantPeripheral(uuid: "periph-dup-1"))
                service.engine.emitEffect(.endFragmentScanPause(token: pauseToken))
            }
        }

        #expect(effects.count == 3)
        if case let .beginFragmentScanPause(token, duration) = effects[0] {
            #expect(token == pauseToken)
            #expect(duration == 5.0)
        } else {
            Issue.record("Expected beginFragmentScanPause as first effect")
        }
        if case let .retireRedundantPeripheral(uuid) = effects[1] {
            #expect(uuid == "periph-dup-1")
        } else {
            Issue.record("Expected retireRedundantPeripheral as second effect")
        }
        if case let .endFragmentScanPause(token) = effects[2] {
            #expect(token == pauseToken)
        } else {
            Issue.record("Expected endFragmentScanPause as third effect")
        }

        // Batch execution on BLELinkLayer completes cleanly without crashing.
        service.linkLayer.apply(effects)
        service.bleQueue.sync {}
    }

    /// Runs `work` on a dedicated OS thread rather than `DispatchQueue.global()`
    /// so heavy parallel Swift Testing load on libdispatch's worker pool cannot
    /// starve the non-blocking assertion.
    private func runOffDispatchPool(
        timeout: TimeInterval = TestConstants.settleTimeout,
        _ work: @escaping @Sendable () -> Void
    ) -> DispatchTimeoutResult {
        let completed = DispatchSemaphore(value: 0)
        let thread = Thread {
            work()
            completed.signal()
        }
        thread.start()
        return completed.wait(timeout: .now() + timeout)
    }

    @Test("readLinkState, snapshots, gossip hasSyncTargets, and connectivity checks never block when bleQueue is stalled")
    func readLinkStateAndSnapshotsNeverBlockOnStalledBLEQueue() {
        let service = makeService()
        let publishedChar = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLELinkLayer.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLELinkLayer.peripheralCharacteristicPermissions
        )
        service.bleQueue.sync {
            service.linkLayer.characteristic = publishedChar
        }

        let enteredBLEQueue = DispatchSemaphore(value: 0)
        let releaseBLEQueue = DispatchSemaphore(value: 0)
        service.bleQueue.async {
            enteredBLEQueue.signal()
            _ = releaseBLEQueue.wait(timeout: .now() + 20.0)
        }
        #expect(enteredBLEQueue.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
        defer { releaseBLEQueue.signal() }

        let results = Mutex((snapshotHadChar: false, hasSyncTargets: true))
        let status = runOffDispatchPool {
            let allLinks = service.linkLayer.snapshotAllLinks()
            let hadChar = allLinks.characteristic === publishedChar
            _ = service.linkLayer.snapshotDirectLinks(preferredPeripheralUUID: "missing-uuid")
            let hasTargets = service.engine.hasSyncTargets()
            service.engine.onEngine {
                service.engine.checkPeerConnectivityOnEngine()
                _ = service.engine.snapshotAllLinks()
                _ = service.engine.snapshotDirectLinks(for: PeerID(str: "0102030405060708"))
            }
            results.withLock {
                $0 = (snapshotHadChar: hadChar, hasSyncTargets: hasTargets)
            }
        }

        #expect(status == .success)
        let snapshot = results.withLock { $0 }
        #expect(snapshot.snapshotHadChar)
        #expect(!snapshot.hasSyncTargets)
    }

    @Test("startMaintenanceTimer and startServices never block when bleQueue is stalled")
    func startMaintenanceTimerAndStartServicesNeverBlockOnStalledBLEQueue() {
        let service = makeService()
        let enteredBLEQueue = DispatchSemaphore(value: 0)
        let releaseBLEQueue = DispatchSemaphore(value: 0)
        service.bleQueue.async {
            enteredBLEQueue.signal()
            _ = releaseBLEQueue.wait(timeout: .now() + 20.0)
        }
        #expect(enteredBLEQueue.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
        defer { releaseBLEQueue.signal() }

        let status = runOffDispatchPool {
            service.linkLayer.startMaintenanceTimer()
            service.startServices()
        }

        #expect(status == .success)
    }

    @Test("retryPendingIdentityReloadIfNeeded and appDidBecomeActive never block caller when messageQueue and bleQueue are stalled")
    func retryPendingIdentityReloadNeverBlocksCallerWhenQueuesAreStalled() {
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let service = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        service.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
        defer {
            keychain.simulatedReadError = nil
        }

        // 1. Normal path (no pending reload): must short-circuit without touching messageQueue or bleQueue.
        do {
            let bleEntered = DispatchSemaphore(value: 0)
            let bleRelease = DispatchSemaphore(value: 0)
            let msgEntered = DispatchSemaphore(value: 0)
            let msgRelease = DispatchSemaphore(value: 0)
            service.bleQueue.async {
                bleEntered.signal()
                _ = bleRelease.wait(timeout: .now() + 20.0)
            }
            service.messageQueue.async {
                msgEntered.signal()
                _ = msgRelease.wait(timeout: .now() + 20.0)
            }
            #expect(bleEntered.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
            #expect(msgEntered.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
            defer {
                bleRelease.signal()
                msgRelease.signal()
            }

            let fastPathStatus = runOffDispatchPool {
                service.engine.retryPendingIdentityReloadIfNeeded()
            }
            #expect(fastPathStatus == .success)

            // Main-thread foreground lifecycle hook must also return without blocking on messageQueue or bleQueue.
            let activeDone = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                service.appDidBecomeActive()
                activeDone.signal()
            }
            #expect(activeDone.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
        }

        // 2. Deferred-reload path (pendingIdentityReload == true): must enqueue async without blocking caller,
        //    then complete the Keychain reload once messageQueue drains.
        let newNoise = Curve25519.KeyAgreement.PrivateKey()
        let newSigning = Curve25519.Signing.PrivateKey()
        #expect(keychain.saveIdentityKey(newNoise.rawRepresentation, forKey: "noiseStaticKey"))
        #expect(keychain.saveIdentityKey(newSigning.rawRepresentation, forKey: "ed25519SigningKey"))

        keychain.simulatedReadError = .deviceLocked
        service.reloadIdentityFromKeychain()
        #expect(service.noiseStaticPublicKeyData() != newNoise.publicKey.rawRepresentation)

        keychain.simulatedReadError = nil
        do {
            let msgEntered = DispatchSemaphore(value: 0)
            let msgRelease = DispatchSemaphore(value: 0)
            service.messageQueue.async {
                msgEntered.signal()
                _ = msgRelease.wait(timeout: .now() + 20.0)
            }
            #expect(msgEntered.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
            defer { msgRelease.signal() }

            let asyncRetryStatus = runOffDispatchPool {
                service.engine.retryPendingIdentityReloadIfNeeded()
            }
            #expect(asyncRetryStatus == .success)
        }

        service._test_fenceEngine()
        #expect(service.noiseStaticPublicKeyData() == newNoise.publicKey.rawRepresentation)
        #expect(service.noiseSigningPublicKeyData() == newSigning.publicKey.rawRepresentation)
    }

    @Test("BLELinkStateStore lock-backed snapshot tracks publishedCharacteristic updates cleanly")
    func linkStateStoreSnapshotTracksPublishedCharacteristic() {
        let store = BLELinkStateStore()
        let queue = DispatchQueue(label: "test.ble.snapshot")
        store.assumeOwnership(of: queue)

        #expect(store.readSnapshot(\.publishedCharacteristic) == nil)
        #expect(!store.readSnapshot(\.hasActiveLinks))

        let char = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLELinkLayer.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLELinkLayer.peripheralCharacteristicPermissions
        )
        queue.sync {
            store.setPublishedCharacteristic(char)
        }
        #expect(store.readSnapshot(\.publishedCharacteristic) === char)

        queue.sync {
            store.setPublishedCharacteristic(nil)
        }
        #expect(store.readSnapshot(\.publishedCharacteristic) == nil)
    }
}
