//
// PrekeyEndToEndTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
import CoreBluetooth
import BitFoundation
@testable import bitchat

/// Forward-secret courier flow through real BLEService instances: Bob gossips
/// a signed prekey bundle, Alice verifies and caches it, seals to a one-time
/// prekey instead of Bob's static key, Carol carries the opaque envelope, and
/// Bob opens it with the matching prekey private.
struct PrekeyEndToEndTests {

    // MARK: - Helpers

    private final class PacketTap: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [BitchatPacket] = []

        func record(_ packet: BitchatPacket) {
            lock.lock(); packets.append(packet); lock.unlock()
        }

        func first(ofType type: MessageType) -> BitchatPacket? {
            lock.lock(); defer { lock.unlock() }
            return packets.first { $0.type == type.rawValue }
        }

        func all(ofType type: MessageType) -> [BitchatPacket] {
            lock.lock(); defer { lock.unlock() }
            return packets.filter { $0.type == type.rawValue }
        }
    }

    private final class NoiseCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var payloads: [(peerID: PeerID, type: NoisePayloadType, payload: Data)] = []

        @MainActor
        func didReceiveTransportEvent(_ event: TransportEvent) {
            guard case let .noisePayloadReceived(peerID, type, payload, _) = event else {
                return
            }
            lock.lock(); payloads.append((peerID, type, payload)); lock.unlock()
        }

        func snapshot() -> [(peerID: PeerID, type: NoisePayloadType, payload: Data)] {
            lock.lock(); defer { lock.unlock() }
            return payloads
        }
    }

    private func makeService() -> (service: BLEService, identityManager: MockIdentityManager) {
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let service = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        service.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
        return (service, identityManager)
    }

    private func authenticateSigningKey(of peer: BLEService, in identityManager: MockIdentityManager) {
        identityManager.bindAuthenticatedSigningPublicKey(
            peer.noiseSigningPublicKeyData(),
            fingerprint: peer.noiseStaticPublicKeyData().sha256Fingerprint()
        )
    }

    private func preseedConnectedPeer(_ peer: BLEService, in service: BLEService) {
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: peer.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("ping".utf8),
            signature: nil,
            ttl: 1
        )
        service._test_handlePacket(packet, fromPeerID: peer.myPeerID)
    }

    /// Broadcast announce + prekey bundle from `peer` and return both packets.
    private func captureAnnounceAndBundle(from peer: BLEService, tap: PacketTap) async throws -> (announce: BitchatPacket, bundle: BitchatPacket) {
        peer.sendBroadcastAnnounce()
        let published = await TestHelpers.waitUntil(
            { tap.first(ofType: .announce) != nil && tap.first(ofType: .prekeyBundle) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(published)
        return (
            announce: try #require(tap.first(ofType: .announce)),
            bundle: try #require(tap.first(ofType: .prekeyBundle))
        )
    }

    // MARK: - Tests

    @Test func prekeySealedMailTravelsViaCourierAndOpens() async throws {
        let (alice, aliceIdentity) = makeService()
        let (carol, _) = makeService()
        let (bob, _) = makeService()
        carol.courierDepositPolicy = { _, _ in .favorite }

        let bobDelegate = NoiseCaptureDelegate()
        bob.eventDelegate = bobDelegate

        let aliceOut = PacketTap()
        alice._test_onOutboundPacket = aliceOut.record
        let carolOut = PacketTap()
        carol._test_onOutboundPacket = carolOut.record
        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        preseedConnectedPeer(carol, in: alice)

        // 1. While Bob is still around, Alice has bound his signing key through
        //    an authenticated Noise session and hears his announce + prekey bundle.
        authenticateSigningKey(of: bob, in: aliceIdentity)
        let (announce, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)
        alice._test_handlePacket(bundlePacket, fromPeerID: bob.myPeerID, preseedPeer: false)

        let cached = await TestHelpers.waitUntil(
            { alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()) },
            timeout: TestConstants.settleTimeout
        )
        #expect(cached)

        // 2. Bob goes dark; Alice seals for him and deposits with Carol.
        //    The envelope must be v2: sealed to a one-time prekey.
        #expect(alice.sendCourierMessage(
            "burn after reading",
            messageID: "prekey-msg-1",
            recipientNoiseKey: bob.noiseStaticPublicKeyData(),
            via: [carol.myPeerID]
        ))
        let deposited = await TestHelpers.waitUntil(
            { aliceOut.first(ofType: .courierEnvelope) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(deposited)
        let depositPacket = try #require(aliceOut.first(ofType: .courierEnvelope))
        let sealedEnvelope = try #require(CourierEnvelope.decode(depositPacket.payload))
        #expect(sealedEnvelope.prekeyID != nil)

        // 3. Carol carries it (opaque, prekey or not).
        carol._test_handlePacket(depositPacket, fromPeerID: alice.myPeerID, signingPublicKey: alice.noiseSigningPublicKeyData())
        let carried = await TestHelpers.waitUntil(
            { !carol.courierStore.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(carried)

        // 4. Bob resurfaces near Carol → handover, and the v2 discriminator
        //    survives the store round-trip.
        bob.sendBroadcastAnnounce()
        let reannounced = await TestHelpers.waitUntil(
            { bobOut.first(ofType: .announce) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(reannounced)
        let handoverTrigger = try #require(bobOut.first(ofType: .announce))
        carol._test_handlePacket(handoverTrigger, fromPeerID: bob.myPeerID, preseedPeer: false)

        let handedOver = await TestHelpers.waitUntil(
            { carolOut.first(ofType: .courierEnvelope) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(handedOver)
        let handoverPacket = try #require(carolOut.first(ofType: .courierEnvelope))
        let handedEnvelope = try #require(CourierEnvelope.decode(handoverPacket.payload))
        #expect(handedEnvelope.prekeyID == sealedEnvelope.prekeyID)

        // 5. Bob opens it with the matching one-time prekey private and sees
        //    Alice as the authenticated sender.
        bob._test_handlePacket(handoverPacket, fromPeerID: carol.myPeerID)
        let received = await TestHelpers.waitUntil(
            { !bobDelegate.snapshot().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(received)

        let delivered = try #require(bobDelegate.snapshot().first)
        #expect(delivered.type == .privateMessage)
        #expect(delivered.peerID == PeerID(hexData: alice.noiseStaticPublicKeyData()))
        let message = try #require(PrivateMessagePacket.decode(from: delivered.payload))
        #expect(message.messageID == "prekey-msg-1")
        #expect(message.content == "burn after reading")

        // 6. Redelivery tolerance: the same envelope arriving via another
        //    packet (spray-and-wait) still decrypts inside the prekey grace
        //    window (asserted at the crypto layer in NoisePrekeyTests), but
        //    the duplicate is absorbed before delivery — the receiver dedups
        //    on the inner message ID, so redundant courier copies never
        //    re-deliver (or re-ack) the same message.
        let redelivery = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: Data(hexString: carol.myPeerID.id) ?? Data(),
            recipientID: handoverPacket.recipientID,
            timestamp: handoverPacket.timestamp + 1,
            payload: handoverPacket.payload,
            signature: nil,
            ttl: 1
        )
        bob._test_handlePacket(redelivery, fromPeerID: carol.myPeerID)
        await bob._test_drainAllPipelines()
        #expect(bobDelegate.snapshot().count == 1)
    }

    @Test func withoutBundleSealingFallsBackToStatic() async throws {
        let (alice, _) = makeService()
        let (bob, _) = makeService()

        let bobDelegate = NoiseCaptureDelegate()
        bob.eventDelegate = bobDelegate
        let aliceOut = PacketTap()
        alice._test_onOutboundPacket = aliceOut.record

        // Bob is a connected "courier" who happens to be the recipient: the
        // envelope reaches him directly and the recipient tag matches.
        preseedConnectedPeer(bob, in: alice)

        // Alice never saw a bundle for Bob → v1 static-sealed envelope.
        #expect(alice.sendCourierMessage(
            "plain static seal",
            messageID: "static-msg-1",
            recipientNoiseKey: bob.noiseStaticPublicKeyData(),
            via: [bob.myPeerID]
        ))
        let deposited = await TestHelpers.waitUntil(
            { aliceOut.first(ofType: .courierEnvelope) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(deposited)
        let depositPacket = try #require(aliceOut.first(ofType: .courierEnvelope))
        let envelope = try #require(CourierEnvelope.decode(depositPacket.payload))
        #expect(envelope.prekeyID == nil)

        // Bob opens the v1 envelope exactly as before the prekey change.
        // (No preseed: Alice is absent from Bob's mesh, so the sender should
        // resolve to her full noise-key ID like the courier case.)
        bob._test_handlePacket(depositPacket, fromPeerID: alice.myPeerID, preseedPeer: false)
        let received = await TestHelpers.waitUntil(
            { !bobDelegate.snapshot().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(received)
        let delivered = try #require(bobDelegate.snapshot().first)
        #expect(delivered.peerID == PeerID(hexData: alice.noiseStaticPublicKeyData()))
        let message = try #require(PrivateMessagePacket.decode(from: delivered.payload))
        #expect(message.content == "plain static seal")
    }

    @Test func unverifiableBundleIsIgnored() async throws {
        let (alice, _) = makeService()
        let (bob, _) = makeService()

        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        // Alice receives Bob's bundle but never authenticated his signing key
        // via Noise: the bundle must not be cached or enter Alice's gossip store.
        let (_, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)
        alice._test_handlePacket(bundlePacket, fromPeerID: bob.myPeerID, preseedPeer: false)

        await alice._test_drainAllPipelines()
        #expect(!alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()))
    }

    @Test func tofuOnlyForgedAnnounceAndPrekeyBundleCannotInterceptCourierMail() async throws {
        let (alice, _) = makeService()
        let (carol, _) = makeService()
        let (bob, _) = makeService()
        let malloryNoise = NoiseEncryptionService(keychain: MockKeychain())

        let aliceOut = PacketTap()
        alice._test_onOutboundPacket = aliceOut.record
        preseedConnectedPeer(carol, in: alice)

        // Mallory has Bob's public Noise key (from a public announce or QR)
        // and self-asserts an announce pairing Bob's Noise key with Mallory's
        // Ed25519 signing key, followed by a prekey bundle signed by Mallory.
        let bobNoiseKey = bob.noiseStaticPublicKeyData()
        let bobPeerID = PeerID(publicKey: bobNoiseKey)
        let fakeAnnounce = AnnouncementPacket(
            nickname: "bob",
            noisePublicKey: bobNoiseKey,
            signingPublicKey: malloryNoise.getSigningPublicKeyData(),
            directNeighbors: nil,
            capabilities: [.prekeys]
        )
        let fakeAnnounceUnsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: bobPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: try #require(fakeAnnounce.encode()),
            signature: nil,
            ttl: 7
        )
        let fakeAnnouncePacket = try #require(malloryNoise.signPacket(fakeAnnounceUnsigned))

        let malloryPrekeyBundle = try #require(malloryNoise.currentPrekeyBundle())
        let forgedUnsigned = PrekeyBundle(
            noiseStaticPublicKey: bobNoiseKey,
            prekeys: malloryPrekeyBundle.prekeys,
            generatedAt: malloryPrekeyBundle.generatedAt,
            signature: Data(count: PrekeyBundle.signatureLength)
        )
        let forgedBundle = PrekeyBundle(
            noiseStaticPublicKey: forgedUnsigned.noiseStaticPublicKey,
            prekeys: forgedUnsigned.prekeys,
            generatedAt: forgedUnsigned.generatedAt,
            signature: try #require(malloryNoise.signData(forgedUnsigned.signableBytes()))
        )
        let forgedBundleUnsignedPacket = BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: Data(hexString: bobPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: try #require(forgedBundle.encode()),
            signature: nil,
            ttl: 7
        )
        let forgedBundlePacket = try #require(malloryNoise.signPacket(forgedBundleUnsignedPacket))

        alice._test_handlePacket(fakeAnnouncePacket, fromPeerID: bobPeerID, preseedPeer: false)
        alice._test_handlePacket(forgedBundlePacket, fromPeerID: bobPeerID, preseedPeer: false)

        await alice._test_drainAllPipelines()
        #expect(!alice.prekeyBundleStore.hasUsableBundle(for: bobNoiseKey))
        #expect(!alice._test_hasGossipPrekeyBundle(for: bobPeerID))

        // Alice seals courier mail for Bob: must fall back to static-key
        // sealing (v1, prekeyID == nil) so Mallory cannot decrypt it.
        #expect(alice.sendCourierMessage(
            "secret for bob",
            messageID: "forged-prekey-regression",
            recipientNoiseKey: bobNoiseKey,
            via: [carol.myPeerID]
        ))
        let deposited = await TestHelpers.waitUntil(
            { aliceOut.first(ofType: .courierEnvelope) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(deposited)
        let depositPacket = try #require(aliceOut.first(ofType: .courierEnvelope))
        let envelope = try #require(CourierEnvelope.decode(depositPacket.payload))
        #expect(envelope.prekeyID == nil)
    }

    @Test func forgedBundleSignatureIsRejected() async throws {
        let (alice, aliceIdentity) = makeService()
        let (bob, _) = makeService()
        authenticateSigningKey(of: bob, in: aliceIdentity)

        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        let (announce, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)

        // Mallory tampers with the gossiped bundle in flight.
        let bundle = try #require(PrekeyBundle.decode(bundlePacket.payload))
        var forgedSignature = bundle.signature
        forgedSignature[0] ^= 0x01
        let forged = PrekeyBundle(
            noiseStaticPublicKey: bundle.noiseStaticPublicKey,
            prekeys: bundle.prekeys,
            generatedAt: bundle.generatedAt,
            signature: forgedSignature
        )
        let forgedPacket = BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: bundlePacket.senderID,
            recipientID: nil,
            timestamp: bundlePacket.timestamp,
            payload: try #require(forged.encode()),
            signature: bundlePacket.signature,
            ttl: bundlePacket.ttl
        )
        alice._test_handlePacket(forgedPacket, fromPeerID: bob.myPeerID, preseedPeer: false)

        await alice._test_drainAllPipelines()
        #expect(!alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()))
    }

    @Test func verifiedBundleEntersGossipStore() async throws {
        let (alice, aliceIdentity) = makeService()
        let (bob, _) = makeService()
        authenticateSigningKey(of: bob, in: aliceIdentity)

        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        let (announce, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)
        alice._test_handlePacket(bundlePacket, fromPeerID: bob.myPeerID, preseedPeer: false)

        let cached = await TestHelpers.waitUntil(
            { alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()) },
            timeout: TestConstants.settleTimeout
        )
        #expect(cached)
        // The verified bundle now participates in Alice's sync rounds.
        #expect(alice._test_hasGossipPrekeyBundle(for: bob.myPeerID))
    }

    @Test func spoofedSenderPrekeyBundleIsRejected() async throws {
        let (alice, aliceIdentity) = makeService()
        let (bob, _) = makeService()
        authenticateSigningKey(of: bob, in: aliceIdentity)

        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        let (announce, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)

        // A relay re-broadcasts Bob's genuine bundle under a fabricated sender
        // ID (the DoS that would multiply cache/gossip entries and exhaust the
        // per-owner cap). Attribution is by the bundle's own key and the outer
        // signature is bound to Bob's sender ID, so the spoof is dropped — no
        // cache entry, and no gossip entry under either the fake or real ID.
        let fakeSender = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        let spoofed = BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: fakeSender,
            recipientID: nil,
            timestamp: bundlePacket.timestamp + 5_000,
            payload: bundlePacket.payload,
            signature: bundlePacket.signature,
            ttl: bundlePacket.ttl
        )
        alice._test_handlePacket(spoofed, fromPeerID: PeerID(hexData: fakeSender), preseedPeer: false)

        await alice._test_drainAllPipelines()
        #expect(!alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()))
        #expect(!alice._test_hasGossipPrekeyBundle(for: bob.myPeerID))
        #expect(!alice._test_hasGossipPrekeyBundle(for: PeerID(hexData: fakeSender)))
    }

    @Test func replayedPrekeyBundleWithFreshTimestampIsRejected() async throws {
        let (alice, aliceIdentity) = makeService()
        let (bob, _) = makeService()
        authenticateSigningKey(of: bob, in: aliceIdentity)

        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        let (announce, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)

        // Rewriting the outer timestamp (to defeat the freshness window)
        // invalidates the packet signature, which covers senderID + timestamp.
        let replay = BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: bundlePacket.senderID,
            recipientID: nil,
            timestamp: bundlePacket.timestamp + 5_000,
            payload: bundlePacket.payload,
            signature: bundlePacket.signature,
            ttl: bundlePacket.ttl
        )
        alice._test_handlePacket(replay, fromPeerID: bob.myPeerID, preseedPeer: false)

        await alice._test_drainAllPipelines()
        #expect(!alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()))
        #expect(!alice._test_hasGossipPrekeyBundle(for: bob.myPeerID))
    }

    @Test func panicResetDropsDeferredPrekeyBundle() async throws {
        let (alice, aliceIdentity) = makeService()
        let (bob, _) = makeService()

        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record
        let (announce, bundlePacket) = try await captureAnnounceAndBundle(from: bob, tap: bobOut)

        // Alice has no Noise-authenticated signing key for Bob, so his bundle
        // waits in the deferred map.
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)
        alice._test_handlePacket(bundlePacket, fromPeerID: bob.myPeerID, preseedPeer: false)
        await alice._test_drainAllPipelines()
        #expect(alice._test_pendingPrekeyBundleCount == 1)

        alice.suspendForPanicReset()
        alice.resetIdentityForPanic(currentNickname: "anon1234", restartServices: false)
        alice.completePanicReset(restartServices: false)
        #expect(alice._test_pendingPrekeyBundleCount == 0)

        // Bob authenticates after the wipe. His next announce must not pull
        // the pre-panic bundle into the prekey store.
        authenticateSigningKey(of: bob, in: aliceIdentity)
        alice._test_handlePacket(announce, fromPeerID: bob.myPeerID, preseedPeer: false)
        await alice._test_drainAllPipelines()
        #expect(!alice.prekeyBundleStore.hasUsableBundle(for: bob.noiseStaticPublicKeyData()))
    }

    @Test func unsentBundleDoesNotStartTheRebroadcastWindow() async throws {
        // The prekey store cannot be read, so the bundle is empty and nothing goes out.
        let keychain = MockKeychain()
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["prekeysV1"]
        let service = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        service.courierStore = CourierStore(persistsToDisk: false)
        service.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
        let tap = PacketTap()
        service._test_onOutboundPacket = tap.record

        service.engine.sendPrekeyBundle()
        await service._test_drainAllPipelines()
        #expect(tap.first(ofType: .prekeyBundle) == nil)

        // Once the store reads again, the next unforced send goes out at once,
        // not after the rebroadcast window.
        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        service.engine.sendPrekeyBundle()
        let sent = await TestHelpers.waitUntil(
            { tap.first(ofType: .prekeyBundle) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(sent)
    }

    @Test func blockedSenderDoesNotConsumePrekeysOrTriggerBundleBroadcast() async throws {
        let (alice, _) = makeService()
        let (carol, _) = makeService()
        let (bob, bobIdentity) = makeService()

        let bobDelegate = NoiseCaptureDelegate()
        bob.eventDelegate = bobDelegate
        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record
        let aliceOut = PacketTap()
        alice._test_onOutboundPacket = aliceOut.record

        let initialBundle = try #require(bob.noiseService.currentPrekeyBundle())
        let bobNoiseKey = bob.noiseStaticPublicKeyData()
        let bobSigningKey = bob.noiseSigningPublicKeyData()

        // Alice and Carol both hold Bob's current prekey bundle; Alice is then blocked.
        #expect(alice.prekeyBundleStore.ingest(initialBundle, signingPublicKey: bobSigningKey))
        #expect(carol.prekeyBundleStore.ingest(initialBundle, signingPublicKey: bobSigningKey))
        bobIdentity.setBlocked(alice.noiseStaticPublicKeyData().sha256Fingerprint(), isBlocked: true)

        // 1. Blocked sender via bridge drop path (prekey 0).
        let blockedBridgeEnvelope = try #require(alice.sealBridgeCourierEnvelope(
            "blocked bridge message",
            messageID: "shared-msg-id",
            recipientNoiseKey: bobNoiseKey
        ))
        #expect(blockedBridgeEnvelope.prekeyID == initialBundle.prekeys[0].id)
        #expect(bob.openBridgedCourierEnvelope(blockedBridgeEnvelope))

        // 2. Blocked sender via BLE courier packet path (prekey 1).
        //    Seed Alice as an eligible depositor so `bob.courierStore.isEmpty`
        //    also confirms `openCourierEnvelope` absorbed the blocked envelope
        //    without falling back to `acceptCourierDeposit`.
        bob.courierDepositPolicy = { _, _ in .favorite }
        alice._test_seedConnectedPeer(
            bob.myPeerID,
            nickname: "bob",
            capabilities: [.prekeys],
            noisePublicKey: bobNoiseKey
        )
        #expect(alice.sendCourierMessage(
            "blocked ble message",
            messageID: "blocked-ble-msg-id",
            recipientNoiseKey: bobNoiseKey,
            via: [bob.myPeerID]
        ))
        let aliceDeposited = await TestHelpers.waitUntil(
            { aliceOut.first(ofType: .courierEnvelope) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(aliceDeposited)
        let blockedBLEPacket = try #require(aliceOut.first(ofType: .courierEnvelope))
        let blockedBLEEnvelope = try #require(CourierEnvelope.decode(blockedBLEPacket.payload))
        #expect(blockedBLEEnvelope.prekeyID == initialBundle.prekeys[1].id)
        bob._test_handlePacket(
            blockedBLEPacket,
            fromPeerID: alice.myPeerID,
            signingPublicKey: alice.noiseSigningPublicKeyData()
        )

        await bob._test_drainAllPipelines()
        await bob._test_drainAllPipelines()
        #expect(bobDelegate.snapshot().isEmpty)
        #expect(bobOut.all(ofType: .prekeyBundle).isEmpty)
        #expect(bob.courierStore.isEmpty)

        let bundleAfterBlocked = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(bundleAfterBlocked.prekeys == initialBundle.prekeys)
        #expect(bundleAfterBlocked.generatedAt == initialBundle.generatedAt)

        // 3. Unblocked Carol using prekey 0 and the same inner message ID still
        //    delivers, consumes prekey 0, and broadcasts the updated bundle.
        let carolEnvelope = try #require(carol.sealBridgeCourierEnvelope(
            "legit message",
            messageID: "shared-msg-id",
            recipientNoiseKey: bobNoiseKey
        ))
        #expect(carolEnvelope.prekeyID == initialBundle.prekeys[0].id)
        #expect(bob.openBridgedCourierEnvelope(carolEnvelope))

        let carolDelivered = await TestHelpers.waitUntil(
            { bobDelegate.snapshot().count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(carolDelivered)
        let delivered = try #require(bobDelegate.snapshot().first)
        #expect(delivered.peerID == PeerID(hexData: carol.noiseStaticPublicKeyData()))
        let deliveredMessage = try #require(PrivateMessagePacket.decode(from: delivered.payload))
        #expect(deliveredMessage.messageID == "shared-msg-id")
        #expect(deliveredMessage.content == "legit message")

        let bundleBroadcast = await TestHelpers.waitUntil(
            { bobOut.all(ofType: .prekeyBundle).count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(bundleBroadcast)
        let bundleAfterCarol = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(!bundleAfterCarol.prekeys.contains(where: { $0.id == initialBundle.prekeys[0].id }))
        #expect(bundleAfterCarol.generatedAt > initialBundle.generatedAt)
    }

    @Test func blockedSenderAtReplenishThresholdDoesNotForceReplenishOrBlockPostUnblockDelivery() async throws {
        let (alice, _) = makeService()
        let (carol, _) = makeService()
        let (bob, bobIdentity) = makeService()

        let bobDelegate = NoiseCaptureDelegate()
        bob.eventDelegate = bobDelegate
        let bobOut = PacketTap()
        bob._test_onOutboundPacket = bobOut.record

        let initialBundle = try #require(bob.noiseService.currentPrekeyBundle())
        let bobNoiseKey = bob.noiseStaticPublicKeyData()
        let bobSigningKey = bob.noiseSigningPublicKeyData()
        #expect(carol.prekeyBundleStore.ingest(initialBundle, signingPublicKey: bobSigningKey))

        // Consume down to the replenish threshold via unblocked Carol so one more
        // consumption would force replenishment and bypass the rebroadcast throttle.
        let consumeToThreshold = LocalPrekeyStore.Policy.batchSize - LocalPrekeyStore.Policy.replenishThreshold
        for index in 0..<consumeToThreshold {
            let env = try #require(carol.sealBridgeCourierEnvelope(
                "warmup-\(index)",
                messageID: "warmup-\(index)",
                recipientNoiseKey: bobNoiseKey
            ))
            #expect(bob.openBridgedCourierEnvelope(env))
        }
        let warmedUp = await TestHelpers.waitUntil(
            { bobDelegate.snapshot().count == consumeToThreshold && bobOut.all(ofType: .prekeyBundle).count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(warmedUp)
        await bob._test_drainAllPipelines()

        let thresholdBundle = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(thresholdBundle.prekeys.count == LocalPrekeyStore.Policy.replenishThreshold)
        #expect(bobOut.all(ofType: .prekeyBundle).count == 1)

        // Blocked Alice sends against the threshold bundle: must neither replenish nor broadcast.
        #expect(alice.prekeyBundleStore.ingest(thresholdBundle, signingPublicKey: bobSigningKey))
        bobIdentity.setBlocked(alice.noiseStaticPublicKeyData().sha256Fingerprint(), isBlocked: true)
        let blockedEnvelope = try #require(alice.sealBridgeCourierEnvelope(
            "blocked-at-threshold",
            messageID: "blocked-threshold-1",
            recipientNoiseKey: bobNoiseKey
        ))
        #expect(bob.openBridgedCourierEnvelope(blockedEnvelope))
        await bob._test_drainAllPipelines()

        #expect(bobDelegate.snapshot().count == consumeToThreshold)
        #expect(bobOut.all(ofType: .prekeyBundle).count == 1)
        let bundleAfterBlocked = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(bundleAfterBlocked.prekeys == thresholdBundle.prekeys)
        #expect(bundleAfterBlocked.generatedAt == thresholdBundle.generatedAt)

        // After unblocking, a redelivery opens cleanly, replenishes to full batch, and broadcasts.
        bobIdentity.setBlocked(alice.noiseStaticPublicKeyData().sha256Fingerprint(), isBlocked: false)
        #expect(bob.openBridgedCourierEnvelope(blockedEnvelope))
        let unblockedDelivered = await TestHelpers.waitUntil(
            { bobDelegate.snapshot().count == consumeToThreshold + 1 && bobOut.all(ofType: .prekeyBundle).count == 2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(unblockedDelivered)

        let bundleAfterUnblock = try #require(bob.noiseService.currentPrekeyBundle())
        #expect(bundleAfterUnblock.prekeys.count == LocalPrekeyStore.Policy.batchSize)
        #expect(!bundleAfterUnblock.prekeys.contains(where: { $0.id == blockedEnvelope.prekeyID }))
        #expect(bundleAfterUnblock.generatedAt > thresholdBundle.generatedAt)
    }
}
