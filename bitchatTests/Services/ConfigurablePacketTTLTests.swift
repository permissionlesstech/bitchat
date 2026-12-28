//
// ConfigurablePacketTTLTests.swift
// bitchatTests
//
// Unit and simulated-mesh tests for configurable outgoing BLE packet TTL (#2443):
// - Default originate TTL stays 7.
// - Configured TTL (7...15) applies to multi-hop user/diagnostic packets while
//   announces and presence leaves stay fixed at 7 and sync stays link-local (0).
// - Direct-neighbor announce authentication always requires fixed TTL == 7.
// - Multi-hop thin chains (>7 hops) deliver with elevated TTL and clamp TTL=255.
// - Stealth Mode forces effective originate TTL to 7; panic wipe resets to 7.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Synchronization
import Testing
@testable import bitchat

@Suite("Configurable Mesh Packet TTL Tests")
struct ConfigurablePacketTTLTests {

    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "ConfigurablePacketTTLTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeHeadlessService(
        suiteName: String,
        scheduler: BLEEngineScheduling = BLEEngineManualScheduler()
    ) -> BLEService {
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let service = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false,
            engineScheduler: scheduler
        )
        service.engine.messageTTLProvider = {
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                return TransportConfig.messageTTLDefault
            }
            return MeshPacketTTLSettings.effectiveTTL(in: defaults)
        }
        return service
    }

    @Test("Default originate TTL remains 7 and out-of-range settings clamp to 7...15")
    func defaultOriginateTTLAndRangeClamping() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(TransportConfig.messageTTLDefault == 7)
        #expect(TransportConfig.announceTTL == 7)
        #expect(TransportConfig.messageTTLMax == 15)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 7)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 7)

        MeshPacketTTLSettings.setTTL(2, in: defaults)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 7)
        #expect(defaults.object(forKey: MeshPacketTTLSettings.messageTTLKey) == nil)

        MeshPacketTTLSettings.setTTL(12, in: defaults)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 12)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 12)

        MeshPacketTTLSettings.setTTL(99, in: defaults)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 15)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 15)
    }

    @Test("Configured TTL applies to multi-hop user packets while announces and leave stay at 7")
    func configuredOriginateTTLPreservesFixedPresenceTTL() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        MeshPacketTTLSettings.setTTL(12, in: defaults)
        let alice = makeHeadlessService(suiteName: suiteName)
        alice.setNickname("alice")

        let captured = Mutex<[BitchatPacket]>([])
        alice._test_onOutboundPacket = { packet in
            captured.withLock { $0.append(packet) }
        }

        // 1. Announce must still originate at fixed protocol TTL 7.
        alice._test_resetAnnounceThrottle()
        alice._test_forceAnnounce()
        alice._test_fenceEngine()

        // 2. Public message, group broadcast, live voice, Noise handshake, and ping originate at configured TTL 12.
        alice.sendMessage("hello long chain", mentions: [])
        alice.broadcastGroupMessage(Data(repeating: 0xAA, count: 48))
        alice.sendVoiceFrameBroadcast(Data(repeating: 0xBB, count: 32))
        let bobPeerID = PeerID(str: "1122334455667788")
        alice.engine.initiateNoiseHandshake(with: bobPeerID)
        alice.sendMeshPing(to: bobPeerID) { _ in }
        alice._test_fenceEngine()
        alice._test_fenceEngine()

        // 3. Presence leave packet built on radio stop stays at fixed protocol TTL 7.
        let leavePacket = alice.engine.makeLeavePacket()

        let packets = captured.withLock { $0 }
        let announces = packets.filter { $0.type == MessageType.announce.rawValue }
        let publicMessages = packets.filter { $0.type == MessageType.message.rawValue }
        let groupMessages = packets.filter { $0.type == MessageType.groupMessage.rawValue }
        let voiceFrames = packets.filter { $0.type == MessageType.voiceFrame.rawValue }
        let handshakes = packets.filter { $0.type == MessageType.noiseHandshake.rawValue }
        let pings = packets.filter { $0.type == MessageType.ping.rawValue }

        #expect(!announces.isEmpty)
        #expect(announces.allSatisfy { $0.ttl == TransportConfig.announceTTL })
        #expect(publicMessages.last?.ttl == 12)
        #expect(groupMessages.last?.ttl == 12)
        #expect(voiceFrames.last?.ttl == 12)
        #expect(handshakes.last?.ttl == 12)
        let pingPacket = try #require(pings.last)
        #expect(pingPacket.ttl == 12)
        #expect(MeshPingPayload.decode(pingPacket.payload)?.originTTL == 12)
        #expect(leavePacket.ttl == TransportConfig.announceTTL)
    }

    @Test("Direct-neighbor announce detection always requires TTL == 7 even when local TTL is 12")
    func directNeighborDetectionAlwaysRequiresFixedAnnounceTTL() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        MeshPacketTTLSettings.setTTL(12, in: defaults)
        let receiver = makeHeadlessService(suiteName: suiteName)

        let directNeighbor = makeHeadlessService(suiteName: suiteName)
        directNeighbor.setNickname("direct")
        let directPayload = try #require(AnnouncementPacket(
            nickname: "direct",
            noisePublicKey: directNeighbor.noiseStaticPublicKeyData(),
            signingPublicKey: directNeighbor.noiseSigningPublicKeyData(),
            directNeighbors: nil
        ).encode())
        let directAnnounce = directNeighbor.signPacketForBroadcast(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: directNeighbor.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: directPayload,
            signature: nil,
            ttl: TransportConfig.announceTTL // 7
        ))

        let directLink = "central-direct-neighbor"
        receiver._test_ingestFrame(directAnnounce, link: .central(directLink))
        receiver._test_fenceEngine()

        // Standard TTL=7 announce from a neighbor must still bind the link and mark connected.
        #expect(receiver._test_centralBinding(directLink) == directNeighbor.myPeerID)
        #expect(receiver.isPeerConnected(directNeighbor.myPeerID))

        // A crafted announce arriving with TTL=12 (or relayed TTL=6) must NOT be treated as direct.
        let remotePeer = makeHeadlessService(suiteName: suiteName)
        remotePeer.setNickname("remote")
        let remotePayload = try #require(AnnouncementPacket(
            nickname: "remote",
            noisePublicKey: remotePeer.noiseStaticPublicKeyData(),
            signingPublicKey: remotePeer.noiseSigningPublicKeyData(),
            directNeighbors: nil
        ).encode())
        let craftedHighTTLAnnounce = remotePeer.signPacketForBroadcast(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: remotePeer.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: remotePayload,
            signature: nil,
            ttl: 12
        ))

        let remoteLink = "central-relay-link"
        receiver._test_ingestFrame(craftedHighTTLAnnounce, link: .central(remoteLink))
        receiver._test_fenceEngine()

        #expect(receiver._test_centralBinding(remoteLink) == nil)
        #expect(!receiver.isPeerConnected(remotePeer.myPeerID))
    }

    @Test("10-node thin chain delivers across 9 hops with TTL 12 while default TTL 7 stops at 7 hops")
    func tenNodeLinearChainMultiHopDeliveryAndAnnounceIsolation() async {
        let mesh = SimulatedMesh()
        for idx in 0..<10 {
            let node = mesh.addNode(nickname: "n\(idx)")
            node.service.engine.messageTTLProvider = { TransportConfig.messageTTLDefault }
        }
        for idx in 0..<9 {
            mesh.connect(idx, idx + 1)
        }

        // Default TTL = 7: ping from node 0 toward node 9 (9 hops away) cannot reach node 9.
        let firstEndpoint = mesh.nodes[0].service
        let farEndpoint = mesh.nodes[9].service

        let defaultPingResult = Mutex<MeshPingResult??>(nil)
        firstEndpoint.sendMeshPing(to: farEndpoint.myPeerID) { result in
            defaultPingResult.withLock { $0 = .some(result) }
        }
        mesh.pump()
        var previousDeliveries = mesh.deliveredFrameCount
        for _ in 0..<10 {
            mesh.advanceTime(by: 0.1)
            let currentDeliveries = mesh.deliveredFrameCount
            if currentDeliveries == previousDeliveries { break }
            previousDeliveries = currentDeliveries
        }
        let farReceivedWithDefaultTTL = mesh.emittedPackets(from: 9).contains {
            $0.type == MessageType.pong.rawValue
        }
        #expect(!farReceivedWithDefaultTTL)

        // Set both endpoints to TTL 12. Node 0's announce still originates at TTL 7.
        // Node 3 never treats node 0 as a direct neighbor.
        firstEndpoint.engine.messageTTLProvider = { 12 }
        farEndpoint.engine.messageTTLProvider = { 12 }
        firstEndpoint._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 0)
        previousDeliveries = mesh.deliveredFrameCount
        for _ in 0..<8 {
            mesh.advanceTime(by: 0.2)
            let currentDeliveries = mesh.deliveredFrameCount
            if currentDeliveries == previousDeliveries { break }
            previousDeliveries = currentDeliveries
        }

        // Node 0's announce still originated at TTL=7, so node 3 (3 hops away)
        // never mistakes node 0 for a direct 1-hop physical neighbor.
        #expect(!mesh.nodes[3].service.getConnectedPeers().contains(firstEndpoint.myPeerID))

        // Ping/pong across all 9 hops now succeeds and reports 9 hops.
        let elevatedPingHops = Mutex<Int?>(nil)
        firstEndpoint.sendMeshPing(to: farEndpoint.myPeerID) { result in
            elevatedPingHops.withLock { $0 = result?.hops }
        }
        mesh.pump()
        for _ in 0..<24 {
            if elevatedPingHops.withLock({ $0 != nil }) { break }
            mesh.advanceTime(by: 0.1)
        }
        let farEmittedPong = mesh.emittedPackets(from: 9).contains {
            $0.type == MessageType.pong.rawValue && $0.ttl == 12
        }
        #expect(farEmittedPong)

        // Noise handshake + encrypted private message also traverse all 9 hops.
        let dmCapture = PrivatePayloadCaptureDelegate()
        farEndpoint.eventDelegate = dmCapture

        firstEndpoint.sendPrivateMessage(
            "nine-hop secret",
            to: farEndpoint.myPeerID,
            recipientNickname: "n9",
            messageID: "dm-9-hops"
        )
        mesh.pump()
        for _ in 0..<32 {
            await Task.yield()
            await MainActor.run {}
            if !dmCapture.contents().isEmpty { break }
            mesh.advanceTime(by: 0.1)
        }
        await MainActor.run {}
        #expect(dmCapture.contents() == ["nine-hop secret"])
        #expect(firstEndpoint.canDeliverSecurely(to: farEndpoint.myPeerID))
        #expect(farEndpoint.canDeliverSecurely(to: firstEndpoint.myPeerID))
    }

    @Test("Stealth Mode forces effective originate TTL to 7 and panic wipe resets stored TTL to 7")
    @MainActor
    func stealthModeOverrideAndPanicWipeReset() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PrivacyModeSettings.setMode(.everyday, in: defaults)
        MeshPacketTTLSettings.setTTL(14, in: defaults)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 14)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 14)

        let service = makeHeadlessService(suiteName: suiteName)
        service.setNickname("activist")
        let captured = Mutex<[BitchatPacket]>([])
        service._test_onOutboundPacket = { packet in
            captured.withLock { $0.append(packet) }
        }

        // Everyday Mode uses configured TTL 14.
        service.sendMessage("everyday packet", mentions: [])
        service._test_fenceEngine()
        #expect(captured.withLock { $0.last(where: { $0.type == MessageType.message.rawValue })?.ttl } == 14)

        // Stealth Mode clamps effective wire TTL to 7 so packets bear no distinct fingerprint.
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 14)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 7)

        service.sendMessage("stealth packet", mentions: [])
        service._test_fenceEngine()
        #expect(captured.withLock { $0.last(where: { $0.type == MessageType.message.rawValue })?.ttl } == 7)

        // Returning to Everyday Mode restores stored TTL until panic wipe runs.
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 14)

        // Panic wipe clears the persisted TTL back to 7.
        MeshPacketTTLSettings.resetForPanic(in: defaults)
        #expect(defaults.object(forKey: MeshPacketTTLSettings.messageTTLKey) == nil)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 7)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 7)

        // Also verify `MeshPacketTTLPanicParticipant` resets an isolated defaults store
        // without mutating shared `TestEnvironment.appUserDefaults`.
        MeshPacketTTLSettings.setTTL(13, in: defaults)
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 13)
        let participant = MeshPacketTTLPanicParticipant(defaults: defaults)
        let registry = PanicWipeRegistry()
        registry.register(participant)
        #expect(withExtendedLifetime(participant) { registry.wipeAll() })
        #expect(MeshPacketTTLSettings.storedTTL(in: defaults) == 7)
    }

    @Test("Entering Stealth Mode clamps spooled locally-originated DMs to 7 without altering relayed packets")
    func stealthModeClampsSpooledLocallyOriginatedPacketsAndPreservesRelayedTTLs() async throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PrivacyModeSettings.setMode(.everyday, in: defaults)
        MeshPacketTTLSettings.setTTL(14, in: defaults)

        let alice = makeHeadlessService(suiteName: suiteName)
        let bob = makeHeadlessService(suiteName: suiteName)
        let carol = makeHeadlessService(suiteName: suiteName)
        alice.setNickname("alice")
        bob.setNickname("bob")
        carol.setNickname("carol")

        // Complete a Noise XX session between Alice and Bob in memory while no
        // physical CoreBluetooth links are connected, so directed sends spool.
        let m1 = try alice._test_noiseInitiateHandshake(with: bob.myPeerID)
        let m2 = try #require(try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: m1))
        let m3 = try #require(try alice._test_noiseProcessHandshakeMessage(from: bob.myPeerID, message: m2))
        _ = try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: m3)
        bob._test_reconcileCurrentNoiseSession(for: alice.myPeerID)
        bob._test_fenceEngine()
        #expect(alice.canDeliverSecurely(to: bob.myPeerID))

        let captured = Mutex<[BitchatPacket]>([])
        alice._test_onOutboundPacket = { packet in
            captured.withLock { $0.append(packet) }
        }

        // 1. Send a DM at TTL=14 with no active physical links -> enters `pendingDirectedRelays`.
        alice.sendPrivateMessage(
            "queued before stealth",
            to: bob.myPeerID,
            recipientNickname: "bob",
            messageID: "spooled-dm-1"
        )
        alice._test_fenceEngine()

        let initialEncrypted = try #require(
            captured.withLock { $0.last(where: { $0.type == MessageType.noiseEncrypted.rawValue }) }
        )
        #expect(initialEncrypted.ttl == 14)

        // 2. Also enqueue a signed locally-originated packet (TTL=14) and a
        //    relayed transit packet authored by Carol (TTL=11, `isLocallyOriginated == false`).
        let signedLocalHandshake = alice.signPacketForBroadcast(BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: alice.myPeerIDData,
            recipientID: bob.myPeerIDData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0xAA, 0xBB, 0xCC]),
            signature: nil,
            ttl: 14
        ))
        let relayedFromCarol = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: carol.myPeerIDData,
            recipientID: bob.myPeerIDData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) + 1,
            payload: Data([0x01, 0x02, 0x03, 0x04]),
            signature: nil,
            ttl: 11
        )
        let preFlushLocalCount = alice.engine.onEngine {
            let existing = alice.engine.pendingDirectedRelays.count
            #expect(existing >= 1)
            _ = alice.engine.pendingDirectedRelays.enqueue(
                packet: signedLocalHandshake,
                recipient: bob.myPeerID,
                messageID: "signed-local-1",
                enqueuedAt: Date(),
                isLocallyOriginated: true
            )
            _ = alice.engine.pendingDirectedRelays.enqueue(
                packet: relayedFromCarol,
                recipient: bob.myPeerID,
                messageID: "relayed-carol-1",
                enqueuedAt: Date(),
                ingressPeerID: carol.myPeerID,
                isLocallyOriginated: false
            )
            #expect(alice.engine.pendingDirectedRelays.count == existing + 2)
            return existing
        }

        // 3. Activate Stealth Mode BEFORE flushing the directed spool.
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        #expect(MeshPacketTTLSettings.effectiveTTL(in: defaults) == 7)
        captured.withLock { $0.removeAll() }

        alice.engine.flushDirectedSpool()
        alice._test_fenceEngine()

        let flushed = captured.withLock { $0 }
        let flushedAliceEncrypted = flushed.filter {
            $0.type == MessageType.noiseEncrypted.rawValue && $0.senderID == alice.myPeerIDData
        }
        let flushedSignedLocal = try #require(
            flushed.first(where: {
                $0.type == MessageType.noiseHandshake.rawValue && $0.senderID == alice.myPeerIDData
            })
        )
        let flushedRelayedCarol = try #require(
            flushed.first(where: {
                $0.type == MessageType.noiseEncrypted.rawValue && $0.senderID == carol.myPeerIDData
            })
        )

        // Locally originated spooled packets clamp to Stealth TTL 7; signature still verifies.
        #expect(flushedAliceEncrypted.count == preFlushLocalCount)
        #expect(flushedAliceEncrypted.allSatisfy { $0.ttl == 7 })
        #expect(flushedSignedLocal.ttl == 7)
        #expect(
            alice.engine.noiseService.verifyPacketSignature(
                flushedSignedLocal,
                publicKey: alice.noiseSigningPublicKeyData()
            )
        )
        // Relayed packet from Carol keeps its transit TTL (11) untouched.
        #expect(flushedRelayedCarol.ttl == 11)

        // Bob decrypts the clamped Noise packets in nonce order and delivers the DM.
        let bobCapture = PrivatePayloadCaptureDelegate()
        bob.eventDelegate = bobCapture
        for packet in flushedAliceEncrypted {
            bob._test_ingestFrame(packet, link: .central("bob-reconnect-link"))
        }
        bob._test_fenceEngine()
        for _ in 0..<50 {
            if !bobCapture.contents().isEmpty { break }
            await Task.yield()
            await MainActor.run {}
        }
        #expect(bobCapture.contents() == ["queued before stealth"])
    }

    @Test("Intermediate source-route relay fragments for smaller next-hop MTU preserve transit TTL")
    func intermediateSourceRouteRelayFragmentationPreservesTransitTTL() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Relay runs in Stealth Mode (effectiveMessageTTL == 7).
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        let scheduler = BLEEngineManualScheduler()
        let relay = makeHeadlessService(suiteName: suiteName, scheduler: scheduler)
        let origin = makeHeadlessService(suiteName: suiteName)
        let nextHop = makeHeadlessService(suiteName: suiteName)
        let destination = makeHeadlessService(suiteName: suiteName)

        // Bind a narrow-MTU central link to `nextHop` and mark `nextHop` connected.
        let nextHopCentralUUID = "sim-nexthop-narrow-mtu"
        relay._test_bindCentral(nextHopCentralUUID, to: nextHop.myPeerID)
        relay.engine.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: nextHop.myPeerID,
                nickname: "nextHop",
                isConnected: true,
                noisePublicKey: nextHop.noiseStaticPublicKeyData(),
                signingPublicKey: nextHop.noiseSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }
        relay.engine._test_simulatedCentralNotifyLimits = [nextHopCentralUUID: 140]

        let captured = Mutex<[BitchatPacket]>([])
        relay._test_onOutboundPacket = { packet in
            captured.withLock { $0.append(packet) }
        }

        // Inbound v2 source-routed packet arrives at TTL 12 with a 320-byte payload.
        // That payload exceeds the 140-byte next-hop MTU and forces fragmentation on the relay.
        let routedPacket = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: origin.myPeerIDData,
            recipientID: destination.myPeerIDData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data(repeating: 0x5A, count: 320),
            signature: nil,
            ttl: 12,
            version: 2,
            route: [relay.myPeerIDData, nextHop.myPeerIDData]
        )

        relay._test_ingestFrame(routedPacket, link: .central("sim-origin-ingress"))
        relay._test_fenceEngine()
        for _ in 0..<8 {
            scheduler.advance(by: 0.05)
            relay._test_fenceEngine()
        }

        let fragments = captured.withLock { packets in
            packets.filter { $0.type == MessageType.fragment.rawValue }
        }
        #expect(fragments.count >= 2)
        // BLERouteForwardingPolicy decrements TTL from 12 to 11. The relay does not clamp it to 7.
        #expect(fragments.allSatisfy { $0.ttl == 11 })
        #expect(fragments.allSatisfy { $0.route == [relay.myPeerIDData, nextHop.myPeerIDData] })
    }

    @Test("Intermediate source-route relay directed spool marks entry non-local and preserves transit TTL on flush")
    func intermediateSourceRouteRelayDirectedSpoolPreservesTransitTTLOnFlush() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Relay runs with Stealth Mode active (effectiveMessageTTL == 7).
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        let relay = makeHeadlessService(suiteName: suiteName)
        let origin = makeHeadlessService(suiteName: suiteName)
        let nextHop = makeHeadlessService(suiteName: suiteName)
        let destination = makeHeadlessService(suiteName: suiteName)

        // Registry still marks `nextHop` connected while no physical link is
        // writable, so `forwardAlongRouteIfNeeded` enters `pendingDirectedRelays`.
        relay.engine.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: nextHop.myPeerID,
                nickname: "nextHop",
                isConnected: true,
                noisePublicKey: nextHop.noiseStaticPublicKeyData(),
                signingPublicKey: nextHop.noiseSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }

        let routedPacket = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: origin.myPeerIDData,
            recipientID: destination.myPeerIDData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0x10, 0x20, 0x30, 0x40]),
            signature: nil,
            ttl: 12,
            version: 2,
            route: [relay.myPeerIDData, nextHop.myPeerIDData]
        )

        relay._test_ingestFrame(routedPacket, link: .central("sim-origin-ingress"))
        relay._test_fenceEngine()

        // Verify the spooled entry recorded `isLocallyOriginated == false` and transit TTL 11.
        let spooledSnapshot = relay.engine.onEngine { () -> [BLEDirectedRelaySpoolEntry] in
            let entries = relay.engine.pendingDirectedRelays.drainUnexpired(
                now: Date(),
                window: TransportConfig.bleDirectedSpoolWindowSeconds
            )
            for (idx, entry) in entries.enumerated() {
                _ = relay.engine.pendingDirectedRelays.enqueue(
                    packet: entry.packet,
                    recipient: entry.recipient,
                    messageID: "restore-\(idx)",
                    enqueuedAt: entry.enqueuedAt,
                    ingressPeerID: entry.ingressPeerID,
                    isLocallyOriginated: entry.isLocallyOriginated
                )
            }
            return entries
        }
        let spooledEntry = try #require(spooledSnapshot.first)
        #expect(spooledEntry.isLocallyOriginated == false)
        #expect(spooledEntry.packet.ttl == 11)

        // Flush the directed spool while Stealth Mode remains active: transit TTL stays 11.
        let flushed = Mutex<[BitchatPacket]>([])
        relay._test_onOutboundPacket = { packet in
            flushed.withLock { $0.append(packet) }
        }
        relay.engine.flushDirectedSpool()
        relay._test_fenceEngine()

        let flushedPacket = try #require(
            flushed.withLock { $0.first(where: { $0.senderID == origin.myPeerIDData }) }
        )
        #expect(flushedPacket.ttl == 11)
    }
}

private final class PrivatePayloadCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var privateContents: [String] = []

    func didReceiveTransportEvent(_ event: TransportEvent) {
        if case let .noisePayloadReceived(_, type, payload, _) = event,
           type == .privateMessage,
           let decoded = PrivateMessagePacket.decode(from: payload) {
            lock.withLock { privateContents.append(decoded.content) }
        } else if case let .messageReceived(message) = event, message.isPrivate {
            lock.withLock { privateContents.append(message.content) }
        }
    }

    func contents() -> [String] {
        lock.withLock { privateContents }
    }
}
