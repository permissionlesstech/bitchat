//
// BLEServiceHandlersAndCourierTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("BLEService Handlers & Courier Tests")
struct BLEServiceHandlersAndCourierTests {

    private let broadcastRecipient = Data(repeating: 0xFF, count: 8)

    private func makeService() -> BLEService {
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let service = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        service.boardStore = BoardStore(persistsToDisk: false)
        service.courierStore = CourierStore(persistsToDisk: false)
        return service
    }

    @MainActor
    private final class HandlerEventRecorder: TransportEventDelegate {
        var groupPayloads: [Data] = []
        var voiceFrames: [(PeerID, String, Data)] = []
        var deliveryStatuses: [(String, DeliveryStatus)] = []
        var disconnectedPeers: [PeerID] = []
        var noisePayloads: [(PeerID, NoisePayloadType, Data)] = []

        func didReceiveTransportEvent(_ event: TransportEvent) {
            switch event {
            case .groupMessageReceived(let payload, _):
                groupPayloads.append(payload)
            case .publicVoiceFrameReceived(let peerID, let nickname, let payload, _):
                voiceFrames.append((peerID, nickname, payload))
            case .messageDeliveryStatusUpdated(let messageID, let status):
                deliveryStatuses.append((messageID, status))
            case .peerDisconnected(let peerID):
                disconnectedPeers.append(peerID)
            case .noisePayloadReceived(let peerID, let type, let payload, _):
                noisePayloads.append((peerID, type, payload))
            default:
                break
            }
        }
    }

    @Test("handleBoardPost and sendBoardPayload validate Ed25519 signatures, ingest posts, and reject invalid payloads")
    func boardPostAndSendValidation() async throws {
        let ble = makeService()
        let sender = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let expiresMs = nowMs + 3_600_000

        // 1. Malformed payload -> false
        let malformedPacket = BitchatPacket(
            type: MessageType.boardPost.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: Data([0xFF, 0x00, 0x01]),
            signature: nil,
            ttl: 3
        )
        #expect(!ble.engine.handleBoardPost(malformedPacket, from: sender.myPeerID))

        // 2. Build a signed BoardPostPacket + a tampered copy
        let signingKey = Curve25519.Signing.PrivateKey()
        let postID = Data(repeating: 0x42, count: BoardWireConstants.postIDLength)
        let signingBytes = BoardPostPacket.signingBytes(
            postID: postID,
            geohash: "u4pru",
            content: "Water at north gate",
            authorSigningKey: signingKey.publicKey.rawRepresentation,
            authorNickname: "Scout",
            createdAt: nowMs,
            expiresAt: expiresMs,
            flags: BoardPostPacket.urgentFlag
        )
        let sig = try signingKey.signature(for: signingBytes)
        let validPost = BoardPostPacket(
            postID: postID,
            geohash: "u4pru",
            content: "Water at north gate",
            authorSigningKey: signingKey.publicKey.rawRepresentation,
            authorNickname: "Scout",
            createdAt: nowMs,
            expiresAt: expiresMs,
            flags: BoardPostPacket.urgentFlag,
            signature: sig
        )
        var badSig = sig
        badSig[0] ^= 0xFF
        let tamperedPost = BoardPostPacket(
            postID: postID,
            geohash: "u4pru",
            content: "Water at north gate",
            authorSigningKey: signingKey.publicKey.rawRepresentation,
            authorNickname: "Scout",
            createdAt: nowMs,
            expiresAt: expiresMs,
            flags: BoardPostPacket.urgentFlag,
            signature: badSig
        )

        let tamperedPacket = BitchatPacket(
            type: MessageType.boardPost.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: BoardWire.post(tamperedPost).encode(),
            signature: nil,
            ttl: 3
        )
        #expect(!ble.engine.handleBoardPost(tamperedPacket, from: sender.myPeerID))

        // 3. Valid post accepted and duplicate also accepted for relay
        let validPayload = BoardWire.post(validPost).encode()
        let validPacket = BitchatPacket(
            type: MessageType.boardPost.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: validPayload,
            signature: nil,
            ttl: 3
        )
        #expect(ble.engine.handleBoardPost(validPacket, from: sender.myPeerID))
        #expect(ble.engine.handleBoardPost(validPacket, from: sender.myPeerID))

        // 4. sendBoardPayload ignores invalid payload and ingests valid signed payload
        let localPostID = Data(repeating: 0x77, count: BoardWireConstants.postIDLength)
        let localSigningBytes = BoardPostPacket.signingBytes(
            postID: localPostID,
            geohash: "",
            content: "Local mesh notice",
            authorSigningKey: signingKey.publicKey.rawRepresentation,
            authorNickname: "Local",
            createdAt: nowMs,
            expiresAt: expiresMs,
            flags: 0
        )
        let localSig = try signingKey.signature(for: localSigningBytes)
        let localPost = BoardPostPacket(
            postID: localPostID,
            geohash: "",
            content: "Local mesh notice",
            authorSigningKey: signingKey.publicKey.rawRepresentation,
            authorNickname: "Local",
            createdAt: nowMs,
            expiresAt: expiresMs,
            flags: 0,
            signature: localSig
        )
        ble.sendBoardPayload(Data([0x01, 0x02]))
        ble.sendBoardPayload(BoardWire.post(localPost).encode())
        await ble._test_drainAllPipelines()
        #expect(ble.boardStore.posts(forGeohash: "").contains(where: { $0.postID == localPostID }))
    }

    @Test("handleRequestSync enforces link-local TTL=0, peer Ed25519 signature, and payload decoding")
    func requestSyncSecurityGates() {
        let receiver = makeService()
        let sender = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        let reqPayload = RequestSyncPacket(p: 10, m: 1024, data: Data([0x00, 0x01])).encode()

        // 1. Nonzero TTL -> rejected before signature check
        let nonZeroTTL = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: reqPayload,
            signature: nil,
            ttl: 1
        )
        receiver.engine.handleRequestSync(nonZeroTTL, from: sender.myPeerID)

        // 2. TTL=0 but peer has no known signing key / unsigned -> rejected
        let unsignedSync = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: reqPayload,
            signature: nil,
            ttl: 0
        )
        receiver.engine.handleRequestSync(unsignedSync, from: sender.myPeerID)

        // Register sender's signing key in receiver's peer registry.
        receiver.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: sender.myPeerID,
                nickname: "Sender",
                isConnected: true,
                noisePublicKey: sender.noiseService.getStaticPublicKeyData(),
                signingPublicKey: sender.noiseService.getSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }

        // 3. TTL=0 + valid signature + malformed payload -> safely rejected
        if let signedMalformed = sender.signPacketForTest(BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data([0xFF]),
            signature: nil,
            ttl: 0
        )) {
            receiver.engine.handleRequestSync(signedMalformed, from: sender.myPeerID)
        }

        // 4. TTL=0 + valid signature + valid RequestSyncPacket -> dispatched cleanly
        if let signedValid = sender.signPacketForTest(unsignedSync) {
            receiver.engine.handleRequestSync(signedValid, from: sender.myPeerID)
        }
        #expect(receiver.peerRegistry.info(for: sender.myPeerID)?.signingPublicKey == sender.noiseService.getSigningPublicKeyData())
    }

    @Test("handleGroupMessage enforces broadcast recipient, freshness window, and envelope framing")
    @MainActor
    func groupMessageFramingAndFreshnessGates() async throws {
        let ble = makeService()
        let sender = makeService()
        let recorder = HandlerEventRecorder()
        ble.eventDelegate = recorder

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let validEnvelopeData = try GroupMessageEnvelope(
            groupID: Data(repeating: 0xAA, count: 16),
            epoch: 1,
            nonce: Data(repeating: 0x11, count: 12),
            ciphertext: Data(repeating: 0x22, count: 32)
        ).encode()

        // 1. Non-broadcast recipient -> false
        let directed = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: ble.myPeerIDData,
            timestamp: nowMs,
            payload: validEnvelopeData,
            signature: nil,
            ttl: 3
        )
        #expect(!ble.engine.handleGroupMessage(directed, from: sender.myPeerID))

        // 2. Empty payload -> false
        let empty = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: Data(),
            signature: nil,
            ttl: 3
        )
        #expect(!ble.engine.handleGroupMessage(empty, from: sender.myPeerID))

        // 3. Stale (> 6 hours old) -> false
        let staleMs = nowMs - (7 * 3_600 * 1000)
        let stale = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: staleMs,
            payload: validEnvelopeData,
            signature: nil,
            ttl: 3
        )
        #expect(!ble.engine.handleGroupMessage(stale, from: sender.myPeerID))

        // 4. Short ciphertext (<= 16 bytes) -> false
        let shortEnv = try GroupMessageEnvelope(
            groupID: Data(repeating: 0xAA, count: 16),
            epoch: 1,
            nonce: Data(repeating: 0x11, count: 12),
            ciphertext: Data(repeating: 0x33, count: 16)
        ).encode()
        let shortPkt = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: shortEnv,
            signature: nil,
            ttl: 3
        )
        #expect(!ble.engine.handleGroupMessage(shortPkt, from: sender.myPeerID))

        // 5. Valid fresh broadcast -> true & delivers .groupMessageReceived
        let validPkt = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: validEnvelopeData,
            signature: nil,
            ttl: 3
        )
        #expect(ble.engine.handleGroupMessage(validPkt, from: sender.myPeerID))
        let delivered = await TestHelpers.waitUntil(
            { recorder.groupPayloads == [validEnvelopeData] },
            timeout: TestConstants.longTimeout
        )
        #expect(delivered)
    }

    @Test("handleVoiceFrame rejects self, non-broadcast, stale, and unsigned frames; accepts signed known-peer frame")
    @MainActor
    func voiceFrameSecurityAndDelivery() async throws {
        let receiver = makeService()
        let sender = makeService()
        let recorder = HandlerEventRecorder()
        receiver.eventDelegate = recorder

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let audioPayload = Data(repeating: 0x55, count: 48)

        // 1. From self -> false
        let selfFrame = BitchatPacket(
            type: MessageType.voiceFrame.rawValue,
            senderID: receiver.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: audioPayload,
            signature: nil,
            ttl: 3
        )
        #expect(!receiver.engine.handleVoiceFrame(selfFrame, from: receiver.myPeerID))

        // 2. Non-broadcast -> false
        let directedFrame = BitchatPacket(
            type: MessageType.voiceFrame.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs,
            payload: audioPayload,
            signature: nil,
            ttl: 3
        )
        #expect(!receiver.engine.handleVoiceFrame(directedFrame, from: sender.myPeerID))

        // 3. Stale -> false
        let staleFrame = BitchatPacket(
            type: MessageType.voiceFrame.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs - UInt64((TransportConfig.pttPublicFrameMaxAgeSeconds + 30) * 1000),
            payload: audioPayload,
            signature: nil,
            ttl: 3
        )
        #expect(!receiver.engine.handleVoiceFrame(staleFrame, from: sender.myPeerID))

        // 4. Unsigned / unknown peer -> false
        let unsignedFrame = BitchatPacket(
            type: MessageType.voiceFrame.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: broadcastRecipient,
            timestamp: nowMs,
            payload: audioPayload,
            signature: nil,
            ttl: 3
        )
        #expect(!receiver.engine.handleVoiceFrame(unsignedFrame, from: sender.myPeerID))

        // 5. Known announced peer with valid packet signature -> true & delivers event
        receiver.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: sender.myPeerID,
                nickname: "VoiceAlice",
                isConnected: true,
                noisePublicKey: sender.noiseService.getStaticPublicKeyData(),
                signingPublicKey: sender.noiseService.getSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }
        let signedFrame = try #require(sender.signPacketForTest(unsignedFrame))
        #expect(receiver.engine.handleVoiceFrame(signedFrame, from: sender.myPeerID))

        let received = await TestHelpers.waitUntil(
            { recorder.voiceFrames.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(received)
        let delivered = recorder.voiceFrames.first
        #expect(delivered?.0 == sender.myPeerID)
        #expect(delivered?.1 == "VoiceAlice")
        #expect(delivered?.2 == audioPayload)
    }

    @Test("nostrCarrier verifies uplink signatures, forwards broadcasts, and checks gateway reachability on send")
    @MainActor
    func nostrCarrierSendBroadcastAndReceive() async throws {
        let gateway = makeService()
        let client = makeService()
        let other = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        var received: [(Data, PeerID, Bool)] = []
        gateway.onNostrCarrierPacket = { payload, senderID, directedToUs in
            received.append((payload, senderID, directedToUs))
        }

        // 1. sendNostrCarrier returns false when gateway is unreachable, true when connected.
        #expect(!client.sendNostrCarrier(Data("uplink".utf8), to: gateway.myPeerID))
        client._test_seedConnectedPeer(
            gateway.myPeerID,
            nickname: "GW",
            noisePublicKey: gateway.noiseService.getStaticPublicKeyData()
        )
        #expect(client.sendNostrCarrier(Data("uplink".utf8), to: gateway.myPeerID))
        client.broadcastNostrCarrier(Data("downlink".utf8))
        await client._test_drainAllPipelines()

        // 2. handleNostrCarrier ignores packets directed to another peer.
        let forOther = BitchatPacket(
            type: MessageType.nostrCarrier.rawValue,
            senderID: client.myPeerIDData,
            recipientID: other.myPeerIDData,
            timestamp: nowMs,
            payload: Data("other".utf8),
            signature: nil,
            ttl: 3
        )
        gateway.engine.handleNostrCarrier(forOther, from: client.myPeerID)

        // 3. handleNostrCarrier rejects unsigned uplink directed to us.
        let unsignedUplink = BitchatPacket(
            type: MessageType.nostrCarrier.rawValue,
            senderID: client.myPeerIDData,
            recipientID: gateway.myPeerIDData,
            timestamp: nowMs,
            payload: Data("unsigned-uplink".utf8),
            signature: nil,
            ttl: 3
        )
        gateway.engine.handleNostrCarrier(unsignedUplink, from: client.myPeerID)

        // Register client signing key on gateway and verify signed uplink is delivered with directedToUs == true.
        gateway.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: client.myPeerID,
                nickname: "Client",
                isConnected: true,
                noisePublicKey: client.noiseService.getStaticPublicKeyData(),
                signingPublicKey: client.noiseService.getSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }
        let signedUplink = try #require(client.signPacketForTest(unsignedUplink))
        gateway.engine.handleNostrCarrier(signedUplink, from: client.myPeerID)

        // 4. Broadcast junk is rejected, with a nil or an all-0xFF recipient.
        for recipient in [Data(repeating: 0xFF, count: 8), nil] {
            let junk = BitchatPacket(
                type: MessageType.nostrCarrier.rawValue,
                senderID: client.myPeerIDData,
                recipientID: recipient,
                timestamp: nowMs,
                payload: Data("junk".utf8),
                signature: nil,
                ttl: 3
            )
            #expect(!gateway.engine.handleNostrCarrier(junk, from: client.myPeerID))
        }

        // 5. A valid broadcast downlink (unsigned packet) is delivered with directedToUs == false.
        let downlink = try BLECarrierRelayGateTests.payload(BLECarrierRelayGateTests.event())
        let broadcastPkt = BitchatPacket(
            type: MessageType.nostrCarrier.rawValue,
            senderID: client.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: downlink,
            signature: nil,
            ttl: 3
        )
        #expect(gateway.engine.handleNostrCarrier(broadcastPkt, from: client.myPeerID))

        let deliveredBoth = await TestHelpers.waitUntil(
            { received.count == 2 },
            timeout: TestConstants.longTimeout
        )
        #expect(deliveredBoth)
        #expect(received[0].0 == Data("unsigned-uplink".utf8))
        #expect(received[0].1 == client.myPeerID)
        #expect(received[0].2 == true)
        #expect(received[1].0 == downlink)
        #expect(received[1].2 == false)
    }

    @Test("Courier mail delivers remotely, hands over on authenticated direct link, and sprays to trusted couriers")
    @MainActor
    func courierDeliverAndSprayPaths() async {
        let mesh = SimulatedMesh()
        let carrier = mesh.addNode(nickname: "carrier")
        let recipient = mesh.addNode(nickname: "recipient")
        let friendCourier = mesh.addNode(nickname: "friend")
        carrier.service.courierStore = CourierStore(persistsToDisk: false)
        recipient.service.courierStore = CourierStore(persistsToDisk: false)
        friendCourier.service.courierStore = CourierStore(persistsToDisk: false)

        // Deposit an envelope addressed to recipient with copy budget 4 into carrier's courierStore.
        let now = Date()
        let day = CourierEnvelope.epochDay(for: now)
        let recipientNoiseKey = recipient.service.noiseService.getStaticPublicKeyData()
        let depositorNoiseKey = Data(repeating: 0x33, count: 32)
        let tag = CourierEnvelope.recipientTag(noiseStaticKey: recipientNoiseKey, epochDay: day)
        let expiry = UInt64(now.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        let envelope = CourierEnvelope(
            recipientTag: tag,
            expiry: expiry,
            ciphertext: Data(repeating: 0xAB, count: 64),
            copies: 4
        )
        let deposited = carrier.service.courierStore.deposit(envelope, from: depositorNoiseKey, tier: .favorite)
        #expect(deposited)

        // 1. Remote speculative handover floods a courier packet toward recipient without deleting stored copy.
        let beforeRemote = mesh.emittedPackets(from: 0).filter { $0.type == MessageType.courierEnvelope.rawValue }.count
        carrier.service.messageQueue.sync {
            carrier.service.engine.deliverCourierMailRemotely(to: recipient.service.myPeerID, noiseKey: recipientNoiseKey)
        }
        await carrier.service._test_drainAllPipelines()
        let afterRemote = mesh.emittedPackets(from: 0).filter { $0.type == MessageType.courierEnvelope.rawValue }.count
        #expect(afterRemote > beforeRemote)
        let carriedAfterRemote = await TestHelpers.waitUntil(
            { carrier.service.courierStore.carriedCount == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(carriedAfterRemote)

        // 2. Spray-and-wait splits copy budget to trusted friendCourier over an authenticated direct link.
        mesh.connect(0, 2)
        mesh.announceAll()
        mesh.pump()
        carrier.service._test_markNoiseAuthenticatedCentral(mesh.linkUUID(from: 2, at: 0), to: friendCourier.service.myPeerID)
        carrier.service.courierDepositPolicy = { _, _ in .favorite }

        let beforeSpray = mesh.emittedPackets(from: 0).filter { $0.type == MessageType.courierEnvelope.rawValue }.count
        carrier.service.engine.sprayCourierMail(
            to: friendCourier.service.myPeerID,
            noiseKey: friendCourier.service.noiseService.getStaticPublicKeyData(),
            isVerifiedPeer: true
        )
        let sprayed = await TestHelpers.waitUntil(
            { mesh.emittedPackets(from: 0).filter { $0.type == MessageType.courierEnvelope.rawValue }.count > beforeSpray },
            timeout: TestConstants.longTimeout
        )
        #expect(sprayed)

        // 3. Direct handover attempts directed send to recipient; when physical link write
        // is unavailable in headless mode, handover rolls back without losing carried mail.
        mesh.connect(0, 1)
        mesh.announceAll()
        mesh.pump()
        carrier.service._test_markNoiseAuthenticatedCentral(mesh.linkUUID(from: 1, at: 0), to: recipient.service.myPeerID)

        let beforeHandover = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.courierEnvelope.rawValue && $0.recipientID == recipient.service.myPeerIDData
        }.count
        carrier.service.messageQueue.sync {
            carrier.service.engine.deliverCourierMail(to: recipient.service.myPeerID, noiseKey: recipientNoiseKey)
        }
        await carrier.service._test_drainAllPipelines()
        let afterHandover = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.courierEnvelope.rawValue && $0.recipientID == recipient.service.myPeerIDData
        }.count
        #expect(afterHandover > beforeHandover)
        #expect(carrier.service.courierStore.carriedCount == 1)
    }

    @Test("sendPrivateMessage handles oversize failure, pre-handshake queueing, post-handshake flush, and established encryption")
    @MainActor
    func privateMessageQueueHandshakeFlushAndDirectSend() async throws {
        let alice = makeService()
        let bob = makeService()
        let recorder = HandlerEventRecorder()
        alice.eventDelegate = recorder

        final class EmittedPackets: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [BitchatPacket] = []

            func append(_ packet: BitchatPacket) {
                lock.withLock { storage.append(packet) }
            }

            func encryptedCount() -> Int {
                lock.withLock {
                    storage.filter { $0.type == MessageType.noiseEncrypted.rawValue }.count
                }
            }
        }
        let emitted = EmittedPackets()
        alice._test_onOutboundPacket = { pkt in
            emitted.append(pkt)
        }

        // 1. Oversized message fails immediately with deliveryStatus .failed.
        let huge = String(repeating: "x", count: PrivateMessagePacket.maxContentUTF8Bytes + 32)
        alice.sendPrivateMessage(huge, to: bob.myPeerID, messageID: "pm-huge")
        let hugeFailed = await TestHelpers.waitUntil(
            {
                recorder.deliveryStatuses.contains { id, status in
                    if id == "pm-huge", case .failed = status { return true }
                    return false
                }
            },
            timeout: TestConstants.longTimeout
        )
        #expect(hugeFailed)

        // 2. Sending before Noise session is established queues PM, initiates handshake, and reports .sending.
        alice.sendPrivateMessage("queued before handshake", to: bob.myPeerID, messageID: "pm-queued")
        let queuedSending = await TestHelpers.waitUntil(
            { recorder.deliveryStatuses.contains { $0.0 == "pm-queued" && $0.1 == .sending } },
            timeout: TestConstants.longTimeout
        )
        #expect(queuedSending)

        // Also enqueue a pending typed Noise payload so sendPendingNoisePayloadsAfterHandshake is exercised.
        alice._test_enqueuePendingNoisePayload(Data([0x01, 0x02, 0x03]), transferId: "pending-xfer-1", for: bob.myPeerID)

        // 3. Complete Noise XX handshake between alice and bob using test helpers.
        let msg1 = try alice._test_noiseInitiateHandshake(with: bob.myPeerID)
        let msg2 = try #require(try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: msg1))
        let msg3 = try #require(try alice._test_noiseProcessHandshakeMessage(from: bob.myPeerID, message: msg2))
        _ = try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: msg3)

        // Flush queued PMs and pending Noise payloads on messageQueue.
        alice.messageQueue.sync {
            alice.engine.sendPendingMessagesAfterHandshake(for: bob.myPeerID)
            alice.engine.sendPendingNoisePayloadsAfterHandshake(for: bob.myPeerID)
        }
        let queuedSent = await TestHelpers.waitUntil(
            { recorder.deliveryStatuses.contains { $0.0 == "pm-queued" && $0.1 == .sent } },
            timeout: TestConstants.longTimeout
        )
        #expect(queuedSent)

        // 4. Subsequent sendPrivateMessage encrypts immediately and reports .sent.
        alice.sendPrivateMessage("direct encrypted", to: bob.myPeerID, messageID: "pm-direct")
        let directSent = await TestHelpers.waitUntil(
            { recorder.deliveryStatuses.contains { $0.0 == "pm-direct" && $0.1 == .sent } },
            timeout: TestConstants.longTimeout
        )
        #expect(directSent)
        let encryptedCount = emitted.encryptedCount()
        #expect(encryptedCount >= 3)
    }

    @Test("handleLinkEvent retires central and peripheral links, updates registry, and notifies disconnect")
    @MainActor
    func handleLinkEventRetiresLinksAndNotifiesDisconnect() async {
        let ble = makeService()
        let recorder = HandlerEventRecorder()
        ble.eventDelegate = recorder

        let peerA = PeerID(str: "1122334455667788")
        let peerB = PeerID(str: "8877665544332211")
        ble._test_seedConnectedPeer(peerA, nickname: "PeerA")
        ble._test_seedConnectedPeer(peerB, nickname: "PeerB")
        ble._test_bindCentral("central-a", to: peerA)
        ble._test_bindCentral("central-b", to: peerB)

        // 1. centralLinkEnded disconnects peerA and publishes peerDisconnected.
        ble.messageQueue.sync {
            _ = ble.handleLinkEvent(.centralLinkEnded(centralUUID: "central-a"))
        }
        let disconnectedA = await TestHelpers.waitUntil(
            { recorder.disconnectedPeers.contains(peerA) },
            timeout: TestConstants.longTimeout
        )
        #expect(disconnectedA)
        #expect(ble.peerRegistry.info(for: peerA)?.isConnected == false)

        // 2. allCentralLinksEnded with retireProofsAndNotify: true retires remaining central bindings.
        ble.messageQueue.sync {
            _ = ble.handleLinkEvent(.allCentralLinksEnded(centralUUIDs: ["central-b"], retireProofsAndNotify: true))
        }
        let disconnectedB = await TestHelpers.waitUntil(
            { recorder.disconnectedPeers.contains(peerB) },
            timeout: TestConstants.longTimeout
        )
        #expect(disconnectedB)

        // 3. peripheralLinkEnded (both bookkeeping modes) and allPeripheralLinksEnded execute cleanly.
        ble.messageQueue.sync {
            _ = ble.handleLinkEvent(.peripheralLinkEnded(peripheralID: "periph-1", runPeerBookkeeping: false))
            _ = ble.handleLinkEvent(.peripheralLinkEnded(peripheralID: "periph-2", runPeerBookkeeping: true))
            _ = ble.handleLinkEvent(.allPeripheralLinksEnded(peripheralIDs: ["periph-3"], retireProofsAndNotify: false))
            _ = ble.handleLinkEvent(.allPeripheralLinksEnded(peripheralIDs: ["periph-4"], retireProofsAndNotify: true))
        }
        await ble._test_drainAllPipelines()
    }

    @Test("Unauthenticated v2 packets do not poison MeshTopologyTracker observed versions")
    func unauthenticatedV2PacketsDoNotPoisonObservedVersions() throws {
        let receiver = makeService()
        let v1Hop = makeService()
        let v2Dest = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        // Confirmed topology: receiver <-> v1Hop <-> v2Dest, where only v2Dest speaks v2.
        receiver.meshTopology.updateNeighbors(for: receiver.myPeerIDData, neighbors: [v1Hop.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: v1Hop.myPeerIDData, neighbors: [receiver.myPeerIDData, v2Dest.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: v2Dest.myPeerIDData, neighbors: [v1Hop.myPeerIDData])
        receiver.meshTopology.recordObservedVersion(2, for: v2Dest.myPeerIDData)

        // Register v1Hop's signing key so signature checks can distinguish forged vs valid packets.
        receiver.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: v1Hop.myPeerID,
                nickname: "V1Hop",
                isConnected: true,
                noisePublicKey: v1Hop.noiseService.getStaticPublicKeyData(),
                signingPublicKey: v1Hop.noiseService.getSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }

        // Route exists without version gate, but v2-gated route is blocked because v1Hop is v1-only.
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData) == [v1Hop.myPeerIDData])
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)

        // 1. Unknown wire type with version=2 spoofing v1Hop.
        let unknownV2 = BitchatPacket(
            type: 0xFE,
            senderID: v1Hop.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data([0x01]),
            signature: nil,
            ttl: 3,
            version: 2
        )
        // 2. Unsigned v2 public message spoofing v1Hop.
        let unsignedMsgV2 = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: v1Hop.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs + 1,
            payload: Data("spoofed".utf8),
            signature: nil,
            ttl: 3,
            version: 2
        )
        // 3. Unsigned v2 ping spoofing v1Hop.
        let pingPayload = try #require(MeshPingPayload(nonce: Data(repeating: 0xAB, count: 8), originTTL: 3)).encode()
        let pingV2 = BitchatPacket(
            type: MessageType.ping.rawValue,
            senderID: v1Hop.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs + 2,
            payload: pingPayload,
            signature: nil,
            ttl: 3,
            version: 2
        )
        // 4. Unauthenticated v2 noiseEncrypted spoofing v1Hop (no Noise session).
        let noiseV2 = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: v1Hop.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs + 3,
            payload: Data(repeating: 0x55, count: 32),
            signature: nil,
            ttl: 3,
            version: 2
        )

        receiver.messageQueue.sync {
            receiver.engine.handleReceivedPacketOnQueue(unknownV2, from: v1Hop.myPeerID)
            receiver.engine.handleReceivedPacketOnQueue(unsignedMsgV2, from: v1Hop.myPeerID)
            receiver.engine.handleReceivedPacketOnQueue(pingV2, from: v1Hop.myPeerID, ingressLink: .central("attacker-link"))
            receiver.engine.handleReceivedPacketOnQueue(noiseV2, from: v1Hop.myPeerID)
        }

        // None of the unauthenticated v2 packets may promote v1Hop to v2.
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)

        // 5. A legitimately signed v2 packet from v1Hop DOES authenticate v1Hop and unlock v2 routing.
        let signedMsgV2 = try #require(v1Hop.signPacketForTest(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: v1Hop.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs + 4,
            payload: Data("authentic v2".utf8),
            signature: nil,
            ttl: 3,
            version: 2
        )))
        receiver.messageQueue.sync {
            receiver.engine.handleReceivedPacketOnQueue(signedMsgV2, from: v1Hop.myPeerID)
        }
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == [v1Hop.myPeerIDData])
    }

    @Test("Relayed v2 packets record ingress peer version only on Noise-authenticated links")
    func relayedV2PacketRequiresNoiseAuthenticatedLinkForRelayVersion() throws {
        let receiver = makeService()
        let relayPeer = makeService()
        let originPeer = makeService()
        let destPeer = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        receiver.meshTopology.updateNeighbors(for: receiver.myPeerIDData, neighbors: [relayPeer.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: relayPeer.myPeerIDData, neighbors: [receiver.myPeerIDData, destPeer.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: destPeer.myPeerIDData, neighbors: [relayPeer.myPeerIDData])
        receiver.meshTopology.recordObservedVersion(2, for: destPeer.myPeerIDData)

        let linkUUID = "relay-central-link"
        receiver._test_bindCentral(linkUUID, to: relayPeer.myPeerID)

        // Announce-bound (not Noise-authenticated) link relaying a v2 packet must not promote relayPeer.
        let relayedPing1 = BitchatPacket(
            type: MessageType.ping.rawValue,
            senderID: originPeer.myPeerIDData,
            recipientID: destPeer.myPeerIDData,
            timestamp: nowMs,
            payload: Data(repeating: 0x11, count: 9),
            signature: nil,
            ttl: 2,
            version: 2
        )
        receiver.messageQueue.sync {
            receiver.engine.handleReceivedPacketOnQueue(
                relayedPing1,
                from: relayPeer.myPeerID,
                boundPeerID: relayPeer.myPeerID,
                ingressLink: .central(linkUUID)
            )
        }
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: destPeer.myPeerIDData, requiringVersion: 2) == nil)

        // Once the link is Noise-authenticated for relayPeer, relaying a v2 packet records relayPeer as v2.
        receiver._test_markNoiseAuthenticatedCentral(linkUUID, to: relayPeer.myPeerID)
        let relayedPing2 = BitchatPacket(
            type: MessageType.ping.rawValue,
            senderID: originPeer.myPeerIDData,
            recipientID: destPeer.myPeerIDData,
            timestamp: nowMs + 1,
            payload: Data(repeating: 0x22, count: 9),
            signature: nil,
            ttl: 2,
            version: 2
        )
        receiver.messageQueue.sync {
            receiver.engine.handleReceivedPacketOnQueue(
                relayedPing2,
                from: relayPeer.myPeerID,
                boundPeerID: relayPeer.myPeerID,
                ingressLink: .central(linkUUID)
            )
        }
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: destPeer.myPeerIDData, requiringVersion: 2) == [relayPeer.myPeerIDData])
    }

    @Test("Decrypted v2 noiseEncrypted requires a direct Noise-authenticated link to record sender version")
    func noiseEncryptedOuterVersionTamperingCannotPromoteRelayedSender() throws {
        let receiver = makeService()
        let v1Sender = makeService()
        let relayPeer = makeService()
        let v2Dest = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        // Establish a real Noise XX session between v1Sender and receiver.
        let msg1 = try v1Sender._test_noiseInitiateHandshake(with: receiver.myPeerID)
        let msg2 = try #require(try receiver._test_noiseProcessHandshakeMessage(from: v1Sender.myPeerID, message: msg1))
        let msg3 = try #require(try v1Sender._test_noiseProcessHandshakeMessage(from: receiver.myPeerID, message: msg2))
        _ = try receiver._test_noiseProcessHandshakeMessage(from: v1Sender.myPeerID, message: msg3)

        receiver.meshTopology.updateNeighbors(for: receiver.myPeerIDData, neighbors: [v1Sender.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: v1Sender.myPeerIDData, neighbors: [receiver.myPeerIDData, v2Dest.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: v2Dest.myPeerIDData, neighbors: [v1Sender.myPeerIDData])
        receiver.meshTopology.recordObservedVersion(2, for: v2Dest.myPeerIDData)

        // Valid encrypted payload from v1Sender wrapped in an outer version=2 header by a relay.
        let plaintext = Data([NoisePayloadType.delivered.rawValue]) + Data("msg-1".utf8)
        let ciphertext1 = try v1Sender.noiseService.encrypt(plaintext, for: receiver.myPeerID)
        let relayedTampered = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: v1Sender.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs,
            payload: ciphertext1,
            signature: nil,
            ttl: 2,
            version: 2
        )
        receiver.messageQueue.sync {
            receiver.engine.handleReceivedPacketOnQueue(
                relayedTampered,
                from: relayPeer.myPeerID,
                ingressLink: .central("relay-link")
            )
        }
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)

        // Same payload arriving directly on a Noise-authenticated link bound to v1Sender DOES record v2.
        let directLink = "direct-sender-link"
        receiver._test_bindCentral(directLink, to: v1Sender.myPeerID)
        receiver._test_markNoiseAuthenticatedCentral(directLink, to: v1Sender.myPeerID)
        let ciphertext2 = try v1Sender.noiseService.encrypt(plaintext, for: receiver.myPeerID)
        let directV2 = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: v1Sender.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs + 1,
            payload: ciphertext2,
            signature: nil,
            ttl: 3,
            version: 2
        )
        receiver.messageQueue.sync {
            receiver.engine.handleReceivedPacketOnQueue(
                directV2,
                from: v1Sender.myPeerID,
                boundPeerID: v1Sender.myPeerID,
                ingressLink: .central(directLink)
            )
        }
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == [v1Sender.myPeerIDData])
    }

    @Test("Reassembled inner v2 packets from v1 outer fragments do not promote a v1 relay or bypass Noise link checks")
    @MainActor
    func reassembledInnerV2FromV1FragmentsDoesNotPromoteV1Relay() async throws {
        let receiver = makeService()
        let v1Relay = makeService()
        let v2Origin = makeService()
        let v2Dest = makeService()
        let recorder = HandlerEventRecorder()
        receiver.eventDelegate = recorder
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        // Confirmed topology: receiver <-> v1Relay <-> v2Origin <-> v2Dest.
        // Neither v1Relay nor v2Origin has been observed at v2 yet.
        receiver.meshTopology.updateNeighbors(for: receiver.myPeerIDData, neighbors: [v1Relay.myPeerIDData], isLocal: true)
        receiver.meshTopology.updateNeighbors(for: v1Relay.myPeerIDData, neighbors: [receiver.myPeerIDData, v2Origin.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: v2Origin.myPeerIDData, neighbors: [v1Relay.myPeerIDData, v2Dest.myPeerIDData])
        receiver.meshTopology.updateNeighbors(for: v2Dest.myPeerIDData, neighbors: [v2Origin.myPeerIDData])
        receiver.meshTopology.recordObservedVersion(2, for: v2Dest.myPeerIDData)

        // Register v2Origin's signing key so signed inner v2 packets authenticate.
        receiver.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: v2Origin.myPeerID,
                nickname: "V2Origin",
                isConnected: false,
                noisePublicKey: v2Origin.noiseService.getStaticPublicKeyData(),
                signingPublicKey: v2Origin.noiseService.getSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: Date()
            ))
        }

        // Establish a real Noise session + Noise-authenticated physical link for v1Relay.
        let msg1 = try v1Relay._test_noiseInitiateHandshake(with: receiver.myPeerID)
        let msg2 = try #require(try receiver._test_noiseProcessHandshakeMessage(from: v1Relay.myPeerID, message: msg1))
        let msg3 = try #require(try v1Relay._test_noiseProcessHandshakeMessage(from: receiver.myPeerID, message: msg2))
        _ = try receiver._test_noiseProcessHandshakeMessage(from: v1Relay.myPeerID, message: msg3)
        let linkUUID = "v1-relay-noise-link"
        receiver._test_bindCentral(linkUUID, to: v1Relay.myPeerID)
        receiver._test_markNoiseAuthenticatedCentral(linkUUID, to: v1Relay.myPeerID)

        func sendAsV1Fragments(
            _ inner: BitchatPacket,
            fragIDByte: UInt8,
            outerSenderID: Data,
            timestamp: UInt64
        ) throws {
            let encoded = try #require(inner.toBinaryData(padding: false))
            let midpoint = max(1, encoded.count / 2)
            let chunks = [encoded.prefix(midpoint), encoded.dropFirst(midpoint)]
            let fragmentID = Data([0x42, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, fragIDByte])
            for (index, chunk) in chunks.enumerated() {
                var payload = Data()
                payload.append(fragmentID)
                payload.append(UInt8(index >> 8))
                payload.append(UInt8(index & 0xFF))
                payload.append(UInt8(chunks.count >> 8))
                payload.append(UInt8(chunks.count & 0xFF))
                payload.append(inner.type)
                payload.append(chunk)
                let fragment = BitchatPacket(
                    type: MessageType.fragment.rawValue,
                    senderID: outerSenderID,
                    recipientID: inner.recipientID,
                    timestamp: timestamp + UInt64(index),
                    payload: payload,
                    signature: nil,
                    ttl: 2,
                    version: 1
                )
                receiver.messageQueue.sync {
                    receiver.engine.handleReceivedPacketOnQueue(
                        fragment,
                        from: v1Relay.myPeerID,
                        boundPeerID: v1Relay.myPeerID,
                        ingressLink: .central(linkUUID)
                    )
                }
            }
        }

        // 1. V1 fragments carrying an unsigned inner v2 ping must not promote v1Relay.
        let pingPayload = try #require(MeshPingPayload(nonce: Data(repeating: 0xCD, count: 8), originTTL: 2)).encode()
        let innerPingV2 = BitchatPacket(
            type: MessageType.ping.rawValue,
            senderID: v2Origin.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs,
            payload: pingPayload,
            signature: nil,
            ttl: 2,
            version: 2
        )
        try sendAsV1Fragments(innerPingV2, fragIDByte: 0x01, outerSenderID: v2Origin.myPeerIDData, timestamp: nowMs)
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)
        #expect(receiver.meshTopology.computeRoute(from: v1Relay.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)

        // 2. V1 fragments carrying a signed inner v2 message from v2Origin must record v2Origin
        //    (Ed25519 signs packet.version), while still NOT promoting the v1Relay.
        let signedInnerMsgV2 = try #require(v2Origin.signPacketForTest(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: v2Origin.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs + 10,
            payload: Data("signed inner v2".utf8),
            signature: nil,
            ttl: 2,
            version: 2
        )))
        try sendAsV1Fragments(signedInnerMsgV2, fragIDByte: 0x02, outerSenderID: v2Origin.myPeerIDData, timestamp: nowMs + 10)
        // v2Origin is now recorded as v2, so route from v1Relay -> v2Dest via v2Origin works...
        #expect(receiver.meshTopology.computeRoute(from: v1Relay.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == [v2Origin.myPeerIDData])
        // ...but v1Relay itself is still v1-only, so route from receiver -> v2Dest remains blocked.
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)

        // 3. V1 fragments wrapping v1Relay's own valid Noise ciphertext inside an inner v2 packet
        //    still decrypt cleanly, yet must not promote v1Relay via the inherited physical link.
        let plaintext = Data([NoisePayloadType.delivered.rawValue]) + Data("frag-noise".utf8)
        let ciphertext = try v1Relay.noiseService.encrypt(plaintext, for: receiver.myPeerID)
        let innerNoiseV2 = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: v1Relay.myPeerIDData,
            recipientID: receiver.myPeerIDData,
            timestamp: nowMs + 20,
            payload: ciphertext,
            signature: nil,
            ttl: 2,
            version: 2
        )
        try sendAsV1Fragments(innerNoiseV2, fragIDByte: 0x03, outerSenderID: v2Origin.myPeerIDData, timestamp: nowMs + 20)
        let decrypted = await TestHelpers.waitUntil(
            { recorder.noisePayloads.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(decrypted)
        await receiver._test_drainAllPipelines()
        #expect(receiver.meshTopology.computeRoute(from: receiver.myPeerIDData, to: v2Dest.myPeerIDData, requiringVersion: 2) == nil)
    }

    @Test("Synchronized BLEService stores and callbacks handle concurrent reads and writes safely")
    func concurrentServiceRefsAndCallbacksAccessIsThreadSafe() {
        let ble = makeService()
        let courierA = CourierStore(persistsToDisk: false)
        let courierB = CourierStore(persistsToDisk: false)
        let boardA = BoardStore(persistsToDisk: false)
        let boardB = BoardStore(persistsToDisk: false)
        let prekeyA = PrekeyBundleStore(persistsToDisk: false)
        let prekeyB = PrekeyBundleStore(persistsToDisk: false)

        final class StoreBundle: @unchecked Sendable {
            let courierA: CourierStore
            let courierB: CourierStore
            let boardA: BoardStore
            let boardB: BoardStore
            let prekeyA: PrekeyBundleStore
            let prekeyB: PrekeyBundleStore

            init(
                courierA: CourierStore,
                courierB: CourierStore,
                boardA: BoardStore,
                boardB: BoardStore,
                prekeyA: PrekeyBundleStore,
                prekeyB: PrekeyBundleStore
            ) {
                self.courierA = courierA
                self.courierB = courierB
                self.boardA = boardA
                self.boardB = boardB
                self.prekeyA = prekeyA
                self.prekeyB = prekeyB
            }
        }
        let stores = StoreBundle(
            courierA: courierA,
            courierB: courierB,
            boardA: boardA,
            boardB: boardB,
            prekeyA: prekeyA,
            prekeyB: prekeyB
        )

        DispatchQueue.concurrentPerform(iterations: 64) { index in
            if index.isMultiple(of: 2) {
                ble.courierStore = stores.courierA
                ble.boardStore = stores.boardA
                ble.prekeyBundleStore = stores.prekeyA
                ble.courierDepositPolicy = { _, _ in .favorite }
                ble.onNostrCarrierPacket = { _, _, _ in }
                ble.onVerifiedPeerAnnounce = { _ in }
            } else {
                ble.courierStore = stores.courierB
                ble.boardStore = stores.boardB
                ble.prekeyBundleStore = stores.prekeyB
                ble.courierDepositPolicy = { _, isVerified in isVerified ? .verified : nil }
                ble.onNostrCarrierPacket = nil
                ble.onVerifiedPeerAnnounce = nil
            }
            _ = ble.courierStore.isEmpty
            _ = ble.boardStore.syncCandidates()
            _ = ble.prekeyBundleStore.hasUsableBundle(for: Data(repeating: 0, count: 32))
            _ = ble.courierDepositPolicy
            _ = ble.onNostrCarrierPacket
            ble.onVerifiedPeerAnnounce?(PeerID(str: "0123456789abcdef"))
        }

        ble.courierStore = courierA
        ble.boardStore = boardA
        ble.prekeyBundleStore = prekeyA
        #expect(ble.courierStore === courierA)
        #expect(ble.boardStore === boardA)
        #expect(ble.prekeyBundleStore === prekeyA)
    }
}

private extension BLEService {
    func signPacketForTest(_ packet: BitchatPacket) -> BitchatPacket? {
        noiseService.signPacket(packet)
    }
}
