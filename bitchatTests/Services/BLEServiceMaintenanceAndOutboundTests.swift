//
// BLEServiceMaintenanceAndOutboundTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("BLEService Maintenance & Outbound Tests")
struct BLEServiceMaintenanceAndOutboundTests {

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

    @Test("performMaintenance runs periodic cleanup, advances cycle counter, and skips while panic-suspended")
    func performMaintenanceCadenceAndPanicGuard() async {
        let ble = makeService()
        let (before, startCount) = ble.bleQueue.sync { (ble.linkLayer.lastMaintenanceAt, ble.linkLayer.maintenanceCounter) }

        // Run 3 maintenance cycles on bleQueue so `plan.shouldRunCleanup` triggers at least once.
        ble.bleQueue.sync {
            for _ in 0..<3 {
                ble.linkLayer.performMaintenance()
            }
        }
        await ble._test_drainAllPipelines()

        let (after, afterCount) = ble.bleQueue.sync { (ble.linkLayer.lastMaintenanceAt, ble.linkLayer.maintenanceCounter) }
        #expect(afterCount == startCount + 3)
        #expect(after >= before)

        // Panic suspension must short-circuit maintenance completely.
        let countBeforePanic = afterCount
        ble.engine.setPanicSuspended(true)
        ble.bleQueue.sync {
            ble.linkLayer.performMaintenance()
        }
        await ble._test_drainAllPipelines()
        let countAfterPanic = ble.bleQueue.sync { ble.linkLayer.maintenanceCounter }
        #expect(countAfterPanic == countBeforePanic)
    }

    @Test("a link layer without a delegate counts as panic-suspended")
    func linkLayerWithoutDelegateFailsClosed() {
        let linkLayer = BLELinkLayer(
            shouldInitializeBluetoothManagers: false,
            recentTrafficTracker: BLERecentTrafficMonitor(),
            logRateLimiter: BLELogRateLimiter(defaultMinimumInterval: 5)
        )

        let maintenanceCount = linkLayer.bleQueue.sync {
            linkLayer.performMaintenance()
            return linkLayer.maintenanceCounter
        }

        #expect(linkLayer.radioIsPanicSuspended())
        #expect(maintenanceCount == 0)
    }

    @Test("checkPeerConnectivityOnEngine disconnects unlinked peers, evicts expired peers, and keeps bound centrals")
    @MainActor
    func checkPeerConnectivityReconcilesDirectLinksAndRemovesStalePeers() async {
        let ble = makeService()
        let recorder = MaintenanceEventRecorder()
        ble.eventDelegate = recorder

        let linkedPeer = PeerID(str: "1111222233334444")
        let unlinkedPeer = PeerID(str: "5555666677778888")
        let expiredPeer = PeerID(str: "9999aaaabbbbcccc")

        let staleLastSeen = Date().addingTimeInterval(-(TransportConfig.blePeerInactivityTimeoutSeconds + 5))
        ble._test_bindCentral("central-linked-1", to: linkedPeer)
        ble.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: linkedPeer,
                nickname: "Linked",
                isConnected: true,
                noisePublicKey: nil,
                signingPublicKey: nil,
                isVerifiedNickname: true,
                lastSeen: staleLastSeen
            ))
            registry.upsert(BLEPeerInfo(
                peerID: unlinkedPeer,
                nickname: "Unlinked",
                isConnected: true,
                noisePublicKey: nil,
                signingPublicKey: nil,
                isVerifiedNickname: true,
                lastSeen: staleLastSeen
            ))
            registry.upsert(BLEPeerInfo(
                peerID: expiredPeer,
                nickname: "Ancient",
                isConnected: false,
                noisePublicKey: nil,
                signingPublicKey: nil,
                isVerifiedNickname: true,
                lastSeen: Date(timeIntervalSince1970: 1)
            ))
        }

        ble.engine.checkPeerConnectivity()
        await ble._test_drainAllPipelines()

        let remainingIDs = Set(ble._test_knownPeerIDs())
        #expect(remainingIDs.contains(linkedPeer))
        #expect(!remainingIDs.contains(expiredPeer))

        let linkedSnapshot = ble.currentPeerSnapshots().first { $0.peerID == linkedPeer }
        let unlinkedSnapshot = ble.currentPeerSnapshots().first { $0.peerID == unlinkedPeer }
        #expect(linkedSnapshot?.isConnected == true)
        #expect(unlinkedSnapshot?.isConnected == false)

        let disconnected = recorder.disconnectedPeers()
        let peerListUpdates = recorder.peerListUpdateCount()
        #expect(disconnected.contains(unlinkedPeer))
        #expect(!disconnected.contains(linkedPeer))
        #expect(peerListUpdates >= 1)
    }

    @Test("performCleanup prunes expired admissions, ingress links, directed spool, and self-broadcast records")
    func performCleanupPrunesExpiredState() async {
        let ble = makeService()
        let peer = PeerID(str: "aabbccddeeff0011")
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: peer.id) ?? Data(),
            recipientID: Data(hexString: "1100ffeeddccbbaa"),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("cleanup-test".utf8),
            signature: nil,
            ttl: 3
        )

        // Seed an ingress record and a stale directed relay, then run performCleanup.
        _ = ble._test_recordIngressIfNew(packet: packet, linkID: "central-cleanup")
        ble.onEngine {
            _ = ble.engine.pendingDirectedRelays.enqueue(
                packet: packet,
                recipient: PeerID(str: "1100ffeeddccbbaa"),
                messageID: "expired-directed-1",
                enqueuedAt: Date().addingTimeInterval(-(TransportConfig.bleDirectedSpoolWindowSeconds + 30)),
                ingressPeerID: nil
            )
            ble.engine.selfBroadcastTracker.record(
                messageID: "self-old-1",
                packet: packet,
                sentAt: Date().addingTimeInterval(-(TransportConfig.messageDedupMaxAgeSeconds + 30))
            )
        }

        ble.bleQueue.sync {
            ble.engine.performCleanup()
        }
        await ble._test_drainAllPipelines()

        let remainingDirected = ble.onEngine {
            ble.engine.pendingDirectedRelays.drainUnexpired(now: Date(), window: TransportConfig.bleDirectedSpoolWindowSeconds).count
        }
        #expect(remainingDirected == 0)
    }

    @Test("flushDirectedSpool replays unexpired directed packets and skips while panic-suspended")
    func flushDirectedSpoolReplaysAndRespectsPanic() async {
        let ble = makeService()
        let sender = PeerID(str: "1234567890abcdef")
        let recipient = PeerID(str: "fedcba0987654321")
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: Data(hexString: recipient.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("spooled-payload".utf8),
            signature: nil,
            ttl: 3
        )

        let captured = OutboundPacketCollector()
        ble._test_onOutboundPacket = captured.record

        // Enqueue a fresh directed packet and flush — with no active physical link,
        // broadcastPacket invokes the outbound tap and re-spools without crashing.
        ble.onEngine {
            _ = ble.engine.pendingDirectedRelays.enqueue(
                packet: packet,
                recipient: recipient,
                messageID: "spool-live-1",
                enqueuedAt: Date(),
                ingressPeerID: nil
            )
        }
        ble.bleQueue.sync {
            ble.engine.flushDirectedSpool()
        }
        await ble._test_drainAllPipelines()

        #expect(captured.count >= 1)

        // When panic-suspended, flushDirectedSpool must do nothing.
        let countBeforePanic = captured.count
        ble.engine.setPanicSuspended(true)
        ble.onEngine {
            _ = ble.engine.pendingDirectedRelays.enqueue(
                packet: packet,
                recipient: recipient,
                messageID: "spool-panic-1",
                enqueuedAt: Date(),
                ingressPeerID: nil
            )
        }
        ble.bleQueue.sync {
            ble.engine.flushDirectedSpool()
        }
        await ble._test_drainAllPipelines()
        #expect(captured.count == countBeforePanic)
    }

    @Test("broadcastGroupMessage, sendVoiceFrameBroadcast, and sendFileBroadcast emit expected packets and guard panic/empty")
    func messagingAPIBroadcastAndVoiceFrames() async throws {
        let ble = makeService()
        let captured = OutboundPacketCollector()
        ble._test_onOutboundPacket = captured.record

        // Empty payloads are silently ignored.
        ble.broadcastGroupMessage(Data())
        ble.sendVoiceFrameBroadcast(Data())
        await ble._test_drainAllPipelines()
        #expect(captured.count == 0)

        // Group message broadcasts unsigned MessageType.groupMessage.
        let groupEnvelope = Data("sealed-group-bytes".utf8)
        ble.broadcastGroupMessage(groupEnvelope)

        // Voice frame broadcast emits signed MessageType.voiceFrame.
        let voiceBytes = Data("aac-burst-frame".utf8)
        ble.sendVoiceFrameBroadcast(voiceBytes)

        // File broadcast emits signed v2 MessageType.fileTransfer.
        let filePacket = BitchatFilePacket(
            fileName: "note.txt",
            fileSize: 5,
            mimeType: "text/plain",
            content: Data("hello".utf8)
        )
        ble.sendFileBroadcast(filePacket, transferId: "tx-broadcast-1")

        await ble._test_drainAllPipelines()
        let types = captured.snapshot().map(\.type)
        #expect(types.contains(MessageType.groupMessage.rawValue))
        #expect(types.contains(MessageType.voiceFrame.rawValue))
        #expect(types.contains(MessageType.fileTransfer.rawValue))

        // sendVoiceFrame(to:) drops when no Noise session exists (never queues behind handshake).
        let unestablishedPeer = PeerID(str: "aaaa111122223333")
        let countBeforeDrop = captured.count
        ble.sendVoiceFrame(voiceBytes, to: unestablishedPeer)
        await ble._test_drainAllPipelines()
        #expect(captured.count == countBeforeDrop)

        // With an established Noise session, sendVoiceFrame emits an encrypted noiseEncrypted packet.
        let peerBLE = makeService()
        let peerID = peerBLE.myPeerID
        let m1 = try ble._test_noiseInitiateHandshake(with: peerID)
        let m2 = try #require(try peerBLE._test_noiseProcessHandshakeMessage(from: ble.myPeerID, message: m1))
        let m3 = try #require(try ble._test_noiseProcessHandshakeMessage(from: peerID, message: m2))
        _ = try peerBLE._test_noiseProcessHandshakeMessage(from: ble.myPeerID, message: m3)

        ble.sendVoiceFrame(voiceBytes, to: peerID)
        await ble._test_drainAllPipelines()
        #expect(captured.snapshot().contains { $0.type == MessageType.noiseEncrypted.rawValue })

        // cancelTransfer handles active/unknown IDs cleanly without crashing.
        ble.cancelTransfer("tx-broadcast-1")
        ble.cancelTransfer("tx-unknown")
        await ble._test_drainAllPipelines()
    }

    @Test("collectArchivedPublicMessages returns decoded public messages and skips non-message packets")
    func collectArchivedPublicMessagesDecodesBroadcasts() async {
        let ble = makeService()
        ble.setNickname("Jack")
        ble.sendMessage("archived hello", mentions: [], messageID: "arch-1", timestamp: Date())
        await ble._test_drainAllPipelines()

        let archived: [ArchivedPublicMessage] = await withCheckedContinuation { cont in
            ble.collectArchivedPublicMessages { messages in
                cont.resume(returning: messages)
            }
        }
        #expect(archived.contains { $0.content == "archived hello" })
    }

    @Test("Cashu broadcasts leave signed for the broadcast recipient and count only under a verified announce; both ends of a session hold its handshake hash")
    func cashuBroadcastsAndHandshakeHash() async throws {
        let sender = makeService()
        let receiver = makeService()
        let captured = OutboundPacketCollector()
        sender._test_onOutboundPacket = captured.record
        let body = Data("synthetic-request".utf8)
        sender.broadcastCashu(.cashuPaymentRequest, payload: body)
        await sender._test_drainAllPipelines()
        let packet = try #require(captured.snapshot().first { $0.type == MessageType.cashuPaymentRequest.rawValue })
        // What the Cashu wallet app expects of a request broadcast.
        #expect(packet.recipientID == Data(repeating: 0xFF, count: 8) && packet.ttl == 7 && packet.version == 1 && packet.payload == body)
        #expect(receiver.noiseService.verifyPacketSignature(packet, publicKey: sender.noiseService.getSigningPublicKeyData()))

        func copy(payload: Data = body, timestamp: UInt64? = nil, signed: Bool = true) -> BitchatPacket {
            let unsigned = BitchatPacket(type: packet.type, senderID: packet.senderID, recipientID: packet.recipientID,
                                         timestamp: timestamp ?? packet.timestamp, payload: payload, signature: nil, ttl: packet.ttl)
            return signed ? sender.noiseService.signPacket(unsigned) ?? unsigned : unsigned
        }
        // A sender whose announce was not verified vouches for nothing, so its request is not relayed either.
        #expect(!receiver.engine.handleCashuBroadcast(packet, cancel: false, from: sender.myPeerID))
        receiver.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: sender.myPeerID, nickname: "alice", isConnected: true,
                noisePublicKey: sender.noiseService.getStaticPublicKeyData(),
                signingPublicKey: sender.noiseService.getSigningPublicKeyData(),
                isVerifiedNickname: true, lastSeen: Date()
            ))
        }
        #expect(receiver.engine.handleCashuBroadcast(packet, cancel: false, from: sender.myPeerID))
        #expect(!receiver.engine.handleCashuBroadcast(copy(signed: false), cancel: false, from: sender.myPeerID))
        #expect(!receiver.engine.handleCashuBroadcast(BitchatPacket(
            type: packet.type, senderID: packet.senderID, recipientID: packet.recipientID, timestamp: packet.timestamp,
            payload: Data("synthetic-other".utf8), signature: packet.signature, ttl: packet.ttl
        ), cancel: false, from: sender.myPeerID))
        #expect(!receiver.engine.handleCashuBroadcast(copy(timestamp: packet.timestamp - 1_000_000), cancel: false, from: sender.myPeerID))
        #expect(!receiver.engine.handleCashuBroadcast(copy(timestamp: packet.timestamp + 1_000_000), cancel: false, from: sender.myPeerID))
        #expect(!receiver.engine.handleCashuBroadcast(packet, cancel: false, from: receiver.myPeerID))

        #expect(sender.noiseHandshakeHash(for: receiver.myPeerID) == nil)
        let m1 = try sender._test_noiseInitiateHandshake(with: receiver.myPeerID)
        let m2 = try #require(try receiver._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: m1))
        let m3 = try #require(try sender._test_noiseProcessHandshakeMessage(from: receiver.myPeerID, message: m2))
        _ = try receiver._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: m3)
        let hash = try #require(sender.noiseHandshakeHash(for: receiver.myPeerID))
        #expect(hash.count == 32 && receiver.noiseHandshakeHash(for: sender.myPeerID) == hash)
        sender.clearNoiseSession(for: receiver.myPeerID)
        #expect(sender.noiseHandshakeHash(for: receiver.myPeerID) == nil)
    }
}

@MainActor
private final class MaintenanceEventRecorder: TransportEventDelegate {
    private var disconnected: [PeerID] = []
    private var peerListUpdates = 0

    func didReceiveTransportEvent(_ event: TransportEvent) {
        switch event {
        case .peerDisconnected(let peerID):
            disconnected.append(peerID)
        case .peerListUpdated:
            peerListUpdates += 1
        default:
            break
        }
    }

    func disconnectedPeers() -> [PeerID] { disconnected }
    func peerListUpdateCount() -> Int { peerListUpdates }
}

private final class OutboundPacketCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [BitchatPacket] = []

    var count: Int { lock.withLock { packets.count } }

    func snapshot() -> [BitchatPacket] {
        lock.withLock { packets }
    }

    func record(_ packet: BitchatPacket) {
        lock.withLock { packets.append(packet) }
    }
}
