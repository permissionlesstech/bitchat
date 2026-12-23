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
import Foundation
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
}
