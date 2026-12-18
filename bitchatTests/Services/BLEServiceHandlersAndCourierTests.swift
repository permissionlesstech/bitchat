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
            initializeBluetoothManagers: false,
            noiseHandshakeTimeout: TestConstants.unlosableInterval,
            noiseResponderHandshakeTimeout: TestConstants.unlosableInterval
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
        #expect(!ble.handleBoardPost(malformedPacket, from: sender.myPeerID))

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
        #expect(!ble.handleBoardPost(tamperedPacket, from: sender.myPeerID))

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
        #expect(ble.handleBoardPost(validPacket, from: sender.myPeerID))
        #expect(ble.handleBoardPost(validPacket, from: sender.myPeerID))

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
    func requestSyncSecurityGates() async throws {
        final class SyncReplySpy: GossipSyncManager.Delegate, @unchecked Sendable {
            private let lock = NSLock()
            private var replies: [(peerID: PeerID, packet: BitchatPacket)] = []
            var snapshot: [(peerID: PeerID, packet: BitchatPacket)] { lock.withLock { replies } }
            func sendPacket(_ packet: BitchatPacket) {}
            func sendPacket(to peerID: PeerID, packet: BitchatPacket) {
                lock.withLock { replies.append((peerID, packet)) }
            }
            func signPacketForBroadcast(_ packet: BitchatPacket) -> BitchatPacket { packet }
            func getConnectedPeers() -> [PeerID] { [] }
            func hasSyncTargets() -> Bool { true }
        }

        let receiver = makeService()
        let sender = makeService()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let syncManager = try #require(receiver.gossipSyncManager)
        let spy = SyncReplySpy()
        syncManager.delegate = spy

        let storedMessage = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: receiver.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data("stored-public-msg".utf8),
            signature: nil,
            ttl: 3
        )
        syncManager.onPublicPacketSeen(storedMessage)

        let reqPayload = RequestSyncPacket(p: 10, m: 1024, data: Data()).encode()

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
        receiver.handleRequestSync(nonZeroTTL, from: sender.myPeerID)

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
        receiver.handleRequestSync(unsignedSync, from: sender.myPeerID)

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
        let signedMalformed = try #require(sender.noiseService.signPacket(BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: sender.myPeerIDData,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data([0xFF]),
            signature: nil,
            ttl: 0
        )))
        receiver.handleRequestSync(signedMalformed, from: sender.myPeerID)
        #expect(spy.snapshot.isEmpty)

        // 4. TTL=0 + valid signature + valid RequestSyncPacket -> replays missing stored packet as RSR
        let signedValid = try #require(sender.noiseService.signPacket(unsignedSync))
        receiver.handleRequestSync(signedValid, from: sender.myPeerID)
        let replied = await TestHelpers.waitUntil(
            { spy.snapshot.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(replied)
        let reply = try #require(spy.snapshot.first)
        #expect(reply.peerID == sender.myPeerID)
        #expect(reply.packet.isRSR)
        #expect(reply.packet.payload == storedMessage.payload)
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
        #expect(!ble.handleGroupMessage(directed, from: sender.myPeerID))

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
        #expect(!ble.handleGroupMessage(empty, from: sender.myPeerID))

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
        #expect(!ble.handleGroupMessage(stale, from: sender.myPeerID))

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
        #expect(!ble.handleGroupMessage(shortPkt, from: sender.myPeerID))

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
        #expect(ble.handleGroupMessage(validPkt, from: sender.myPeerID))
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
        #expect(!receiver.handleVoiceFrame(selfFrame, from: receiver.myPeerID))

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
        #expect(!receiver.handleVoiceFrame(directedFrame, from: sender.myPeerID))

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
        #expect(!receiver.handleVoiceFrame(staleFrame, from: sender.myPeerID))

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
        #expect(!receiver.handleVoiceFrame(unsignedFrame, from: sender.myPeerID))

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
        let signedFrame = try #require(sender.noiseService.signPacket(unsignedFrame))
        #expect(receiver.handleVoiceFrame(signedFrame, from: sender.myPeerID))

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
        gateway.handleNostrCarrier(forOther, from: client.myPeerID)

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
        gateway.handleNostrCarrier(unsignedUplink, from: client.myPeerID)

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
        let signedUplink = try #require(client.noiseService.signPacket(unsignedUplink))
        gateway.handleNostrCarrier(signedUplink, from: client.myPeerID)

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
            #expect(!gateway.handleNostrCarrier(junk, from: client.myPeerID))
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
        #expect(gateway.handleNostrCarrier(broadcastPkt, from: client.myPeerID))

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
            carrier.service.deliverCourierMailRemotely(to: recipient.service.myPeerID, noiseKey: recipientNoiseKey)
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
        carrier.service.sprayCourierMail(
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
            carrier.service.deliverCourierMail(to: recipient.service.myPeerID, noiseKey: recipientNoiseKey)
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

        var emitted: [BitchatPacket] = []
        let lock = NSLock()
        alice._test_onOutboundPacket = { pkt in
            lock.withLock { emitted.append(pkt) }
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
            alice.sendPendingMessagesAfterHandshake(for: bob.myPeerID)
            alice.sendPendingNoisePayloadsAfterHandshake(for: bob.myPeerID)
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
        let encryptedCount = lock.withLock { emitted.filter { $0.type == MessageType.noiseEncrypted.rawValue }.count }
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
            ble.handleLinkEvent(.centralLinkEnded(centralUUID: "central-a"))
        }
        let disconnectedA = await TestHelpers.waitUntil(
            { recorder.disconnectedPeers.contains(peerA) },
            timeout: TestConstants.longTimeout
        )
        #expect(disconnectedA)
        #expect(ble.peerRegistry.info(for: peerA)?.isConnected == false)

        // 2. allCentralLinksEnded with retireProofsAndNotify: true retires remaining central bindings.
        ble.messageQueue.sync {
            ble.handleLinkEvent(.allCentralLinksEnded(centralUUIDs: ["central-b"], retireProofsAndNotify: true))
        }
        let disconnectedB = await TestHelpers.waitUntil(
            { recorder.disconnectedPeers.contains(peerB) },
            timeout: TestConstants.longTimeout
        )
        #expect(disconnectedB)

        // 3. peripheralLinkEnded (both bookkeeping modes) and allPeripheralLinksEnded execute cleanly.
        ble.messageQueue.sync {
            ble.handleLinkEvent(.peripheralLinkEnded(peripheralID: "periph-1", runPeerBookkeeping: false))
            ble.handleLinkEvent(.peripheralLinkEnded(peripheralID: "periph-2", runPeerBookkeeping: true))
            ble.handleLinkEvent(.allPeripheralLinksEnded(peripheralIDs: ["periph-3"], retireProofsAndNotify: false))
            ble.handleLinkEvent(.allPeripheralLinksEnded(peripheralIDs: ["periph-4"], retireProofsAndNotify: true))
        }
        await ble._test_drainAllPipelines()
    }
}
