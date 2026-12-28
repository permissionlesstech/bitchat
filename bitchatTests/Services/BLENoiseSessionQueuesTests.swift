import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLENoiseSessionQueuesTests {

    @Test func enteringStealthDiscardsOnlyQueuedNostrRouteExchanges() {
        let peer = PeerID(str: "1234567890abcdef")
        var queue = BLENoiseSessionQueues()
        let route = Data([NoisePayloadType.nostrRouteExchange.rawValue, 0x11])
        let receipt = Data([NoisePayloadType.readReceipt.rawValue, 0x22])
        _ = queue.appendTypedPayload(route, for: peer)
        _ = queue.appendTypedPayload(receipt, for: peer)
        queue.discardNostrRouteExchanges()
        #expect(queue.takeTypedPayloads(for: peer).map(\.payload) == [receipt])
    }
    @Test
    func privateMessagesDrainInPeerOrderAndClearOnlyThatPeer() {
        let firstPeer = PeerID(str: "aaaaaaaaaaaaaaaa")
        let secondPeer = PeerID(str: "bbbbbbbbbbbbbbbb")
        var queues = BLENoiseSessionQueues()

        let expiry = Date().addingTimeInterval(60)
        queues.appendPrivateMessage(content: "first", messageID: "m1", for: firstPeer, expiresAt: expiry)
        queues.appendPrivateMessage(content: "second", messageID: "m2", for: firstPeer, expiresAt: expiry)
        queues.appendPrivateMessage(content: "other", messageID: "m3", for: secondPeer, expiresAt: expiry)

        let drained = queues.takePrivateMessages(for: firstPeer)

        #expect(drained == [
            BLEPendingPrivateMessage(content: "first", messageID: "m1", expiresAt: expiry),
            BLEPendingPrivateMessage(content: "second", messageID: "m2", expiresAt: expiry)
        ])
        #expect(queues.takePrivateMessages(for: firstPeer).isEmpty)
        #expect(queues.takePrivateMessages(for: secondPeer) == [
            BLEPendingPrivateMessage(content: "other", messageID: "m3", expiresAt: expiry)
        ])
    }

    @Test
    func prependPrivateMessagesRestoresFailedMessagesAheadOfNewerOnes() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()

        queues.appendPrivateMessage(content: "new", messageID: "m2", for: peerID)
        queues.prependPrivateMessages([
            BLEPendingPrivateMessage(content: "retry", messageID: "m1", expiresAt: .distantFuture)
        ], for: peerID)

        #expect(queues.takePrivateMessages(for: peerID).map(\.messageID) == ["m1", "m2"])
    }

    @Test
    func privateMessageRetriesKeepTheOriginalDeadlineAndPeerScope() {
        let stable = PeerID(hexData: Data(repeating: 0xAB, count: 32))
        let short = stable.toShort()
        let other = PeerID(str: "bbbbbbbbbbbbbbbb")
        let now = Date(timeIntervalSince1970: 1234)
        let expiry = now.addingTimeInterval(10)
        var queues = BLENoiseSessionQueues()
        queues.appendPrivateMessage(content: "retry", messageID: "same", for: short, expiresAt: expiry, now: now)
        queues.appendPrivateMessage(content: "retry", messageID: "same", for: stable, expiresAt: .distantFuture, now: now)
        queues.appendPrivateMessage(content: "other", messageID: "same", for: other, expiresAt: .distantFuture, now: now)

        let failed = queues.takePrivateMessages(for: stable, now: now)
        #expect(failed.map(\.expiresAt) == [expiry])
        queues.prependPrivateMessages(failed + failed, for: short, now: now)
        #expect(queues.takePrivateMessages(for: short, now: now) == failed)
        queues.prependPrivateMessages(failed, for: short, now: now)
        let later = expiry.addingTimeInterval(1)
        #expect(queues.takePrivateMessages(for: stable, now: later).isEmpty)
        queues.prependPrivateMessages(failed, for: short, now: later)
        #expect(queues.takePrivateMessages(for: stable, now: now).isEmpty)
        queues.appendPrivateMessage(content: "new", messageID: "same", for: short)
        queues.removePrivateMessage("same", for: stable)
        #expect(queues.takePrivateMessages(for: short).isEmpty)
        #expect(queues.takePrivateMessages(for: other).map(\.content) == ["other"])
    }

    @Test
    func evictionOnlyReturnsTheLatestHandoffForRetry() {
        let peer = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()
        let previous = PrivateMessageHandoff()
        let current = PrivateMessageHandoff(secure: true, retryEvicted: {})
        queues.rateLimitedDrains[peer] = .init(generation: UUID())
        for handoff in [previous, current] {
            queues.appendPrivateMessage(content: "first", messageID: "m", for: peer, handoff: handoff)
        }
        #expect(current.state == .queued)
        for index in 0..<PrivateMessageRetention.maxMessagesPerPeer {
            queues.appendPrivateMessage(content: "other", messageID: String(index), for: peer)
        }
        #expect(previous.state == .queued)
        #expect(current.state == .evicted)
        #expect(queues.rateLimitedDrains[peer]?.retryEvicted != nil)
        queues.removeAll()
        #expect(queues.rateLimitedDrains.isEmpty)
    }

    @Test
    func preHandshakePrivateMessagesRespectCapacityAndIdleExpiry() {
        let peer = PeerID(str: "aaaaaaaaaaaaaaaa")
        let now = Date(timeIntervalSince1970: 1234)
        let expiry = now.addingTimeInterval(10)
        let capacity = PrivateMessageRetention.maxMessagesPerPeer
        var queues = BLENoiseSessionQueues()
        for index in 0...capacity {
            queues.appendPrivateMessage(content: "payload", messageID: String(index), for: peer, expiresAt: expiry, now: now)
        }
        let pending = queues.takePrivateMessages(for: peer, now: now)
        #expect(pending.map(\.messageID) == (1...capacity).map { String($0) })
        queues.prependPrivateMessages(pending, for: peer, now: now)
        queues.pruneExpiredPrivateMessages(now: expiry.addingTimeInterval(1))
        #expect(queues.isEmpty)
    }

    @Test
    func typedPayloadsDrainIndependentlyFromPrivateMessages() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()

        queues.appendPrivateMessage(content: "queued", messageID: "m1", for: peerID)
        queues.appendTypedPayload(Data([0x01]), for: peerID)
        queues.appendTypedPayload(Data([0x02]), for: peerID)

        #expect(queues.takeTypedPayloads(for: peerID) == [
            BLEPendingTypedPayload(payload: Data([0x01]), transferId: nil),
            BLEPendingTypedPayload(payload: Data([0x02]), transferId: nil)
        ])
        #expect(queues.takeTypedPayloads(for: peerID).isEmpty)
        #expect(queues.takePrivateMessages(for: peerID).map(\.messageID) == ["m1"])
    }

    @Test
    func removeAllClearsBothQueueTypes() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()

        queues.appendPrivateMessage(content: "queued", messageID: "m1", for: peerID)
        queues.appendTypedPayload(Data([0x01]), for: peerID)
        queues.removeAll()

        #expect(queues.isEmpty)
    }

    @Test
    func transferIDSurvivesHandshakeQueueAndCanBeCancelledBeforeDrain() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()

        queues.appendTypedPayload(Data([0x20, 0xAA]), transferId: "media-1", for: peerID)
        queues.appendTypedPayload(Data([0x01, 0xBB]), for: peerID)

        let removed = queues.removeTypedPayload(transferId: "media-1")
        let removedAgain = queues.removeTypedPayload(transferId: "media-1")
        #expect(removed)
        #expect(!removedAgain)
        #expect(queues.takeTypedPayloads(for: peerID) == [
            BLEPendingTypedPayload(payload: Data([0x01, 0xBB]), transferId: nil)
        ])
    }

    @Test
    func controlPayloadsDeduplicateAndRespectPerPeerCapWhilePreservingMedia() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()
        let readPayload = BLENoisePayloadFactory.readReceipt(originalMessageID: "dup-id")

        // Identical control payloads deduplicate and never evict.
        #expect(queues.appendTypedPayload(readPayload, for: peerID) == nil)
        #expect(queues.appendTypedPayload(readPayload, for: peerID) == nil)
        #expect(queues.takeTypedPayloads(for: peerID).count == 1)

        // Filling past maxTypedPayloadsPerPeer evicts oldest control payload
        // first while keeping tracked media transfers intact, and returns
        // each evicted payload so callers can unmark dropped read receipts.
        #expect(queues.appendTypedPayload(Data([0x20, 0x01]), transferId: "keep-media", for: peerID) == nil)
        var evictedPayloads: [BLEPendingTypedPayload] = []
        for index in 0..<(BLENoiseSessionQueues.maxTypedPayloadsPerPeer + 5) {
            if let evicted = queues.appendTypedPayload(
                BLENoisePayloadFactory.readReceipt(originalMessageID: "msg-\(index)"),
                for: peerID
            ) {
                evictedPayloads.append(evicted)
            }
        }

        let drained = queues.takeTypedPayloads(for: peerID)
        #expect(drained.count == BLENoiseSessionQueues.maxTypedPayloadsPerPeer)
        #expect(drained.contains(where: { $0.transferId == "keep-media" }))
        #expect(evictedPayloads.count == 6)
        #expect(evictedPayloads.map(\.payload) == (0..<6).map {
            BLENoisePayloadFactory.readReceipt(originalMessageID: "msg-\($0)")
        })
    }

    @Test
    func typedPayloadsNormalize64HexAnd16HexAliasesToSameSlot() {
        let full64Hex = PeerID(hexData: Data(repeating: 0xCD, count: 32))
        let short16Hex = full64Hex.toShort()
        var queues = BLENoiseSessionQueues()

        let receipt = BLENoisePayloadFactory.readReceipt(originalMessageID: "msg-alias")
        let media = Data([NoisePayloadType.privateFile.rawValue, 0x42])

        let evicted1 = queues.appendTypedPayload(receipt, for: full64Hex)
        // Same control payload queued under 16-hex deduplicates against the 64-hex entry.
        let evicted2 = queues.appendTypedPayload(receipt, for: short16Hex)
        let evicted3 = queues.appendTypedPayload(media, transferId: "tx-64", for: full64Hex)
        #expect(evicted1 == nil)
        #expect(evicted2 == nil)
        #expect(evicted3 == nil)

        #expect(queues.typedPayloadCount(for: full64Hex) == 2)
        #expect(queues.typedPayloadCount(for: short16Hex) == 2)

        // Draining under the 16-hex wire ID (as happens on Noise establishment)
        // drains everything queued under the 64-hex stable key.
        let drained = queues.takeTypedPayloads(for: short16Hex)
        #expect(drained == [
            BLEPendingTypedPayload(payload: receipt, transferId: nil),
            BLEPendingTypedPayload(payload: media, transferId: "tx-64")
        ])
        #expect(queues.typedPayloadCount(for: full64Hex) == 0)
        let drainedAgain = queues.takeTypedPayloads(for: full64Hex)
        #expect(drainedAgain.isEmpty)
    }
}

/// A delivery ACK may arrive from another transport before BLE is ready.
@MainActor
struct BLEPendingDeliveryTests {
    private final class SendRecorder: TransportEventDelegate {
        var sentIDs: [String] = []

        func didReceiveTransportEvent(_ event: TransportEvent) {
            if case .messageDeliveryStatusUpdated(let id, .sent) = event {
                sentIDs.append(id)
            }
        }
    }

    @Test
    func delayedHandoffKeepsOriginalDeadlineAndRouterOwnsRetirement() {
        let mesh = SimulatedMesh()
        let sender = mesh.addNode(nickname: "Sender").service
        let stable = PeerID(hexData: Data(repeating: 0xAB, count: 32))
        let short = stable.toShort()
        let composed = Date().addingTimeInterval(-3600)
        var clock = composed
        let router = MessageRouter(
            transports: [sender],
            now: { clock },
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )
        func pending() -> [BLEPendingPrivateMessage] {
            sender.onEngine {
                var snapshot = sender.engine.pendingNoiseSessionQueues
                return snapshot.takePrivateMessages(for: short)
            }
        }

        router.sendPrivate("original", to: stable, recipientNickname: "Peer", messageID: "m1")
        #expect(pending().isEmpty)
        clock = Date()
        sender._test_seedConnectedPeer(short, nickname: "Peer")
        router.flushOutbox(for: short)
        #expect(pending().map(\.expiresAt) == [composed.addingTimeInterval(PrivateMessageRetention.lifetime)])

        router.sendPrivate("replacement", to: stable, recipientNickname: "Peer", messageID: "m1")
        #expect(pending().map(\.content) == ["replacement"])
        clock = clock.addingTimeInterval(PrivateMessageRetention.lifetime + 1)
        router.cleanupExpiredMessages()
        #expect(pending().isEmpty)

        router.sendPrivate("another", to: stable, recipientNickname: "Peer", messageID: "m2")
        #expect(pending().map(\.messageID) == ["m2"])
        router.wipeOutbox()
        #expect(pending().isEmpty)
    }

    @Test(arguments: [(false, 2), (true, 2), (false, PrivateMessageRetention.maxMessagesPerPeer)])
    func authenticationRecoversOnlyEvictedDMsAcrossPeerAliases(indirect: Bool, overflow: Int) async throws {
        let mesh = SimulatedMesh()
        let node = mesh.addNode(nickname: "Sender")
        let sender = node.service
        let receiver = mesh.addNode(nickname: "Receiver").service
        let short = receiver.myPeerID
        let stable = PeerID(hexData: receiver.noiseStaticPublicKeyData())
        try #require(stable != short && stable.toShort() == short)
        let recorder = SendRecorder()
        sender.eventDelegate = recorder
        let router = MessageRouter(
            transports: [sender],
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )

        // Both outbox queues fit individually. BLE shares one limit across them.
        let capacity = PrivateMessageRetention.maxMessagesPerPeer
        let ids = (0..<(capacity + overflow)).map { "queued-\($0)" }
        for (index, id) in ids.enumerated() {
            let peer = index.isMultiple(of: 2) ? short : stable
            router.sendPrivate("hello", to: peer, recipientNickname: "Receiver", messageID: id)
        }
        sender._test_seedConnectedPeer(short, nickname: "Receiver")
        router.flushOutbox(for: short)
        func pendingIDs() -> [String] {
            sender.onEngine {
                var snapshot = sender.engine.pendingNoiseSessionQueues
                return snapshot.takePrivateMessages(for: short).map(\.messageID)
            }
        }
        let pending = pendingIDs()
        try #require(pending.count == capacity)
        let evicted = Set(ids).subtracting(pending)
        try #require(evicted.count == overflow)
        var expected = Set(ids)
        if overflow < capacity {
            let acknowledged = try #require(evicted.sorted().first)
            try #require(router.markDelivered(acknowledged, for: [short, stable]))
            expected.remove(acknowledged)
        }

        await Task.detached {
            mesh.connect(0, 1)
            mesh.announceAll()
            mesh.settleUntil {
                sender.canDeliverSecurely(to: short) && receiver.canDeliverSecurely(to: sender.myPeerID)
            }
        }.value
        try #require(sender.canDeliverSecurely(to: short))
        if indirect {
            sender._test_seedConnectedPeer(PeerID(str: "aaaaaaaaaaaaaaaa"), nickname: "Relay")
            sender.peerRegistry.mutate { $0.markDisconnected(short) }
            try #require(!sender.isPeerConnected(short) && sender.isPeerReachable(short))
        }
        router.retrySecurePrivateMessagesAfterAuthentication(for: [short, stable])
        // The engine scheduler is manual, while the Noise limiter uses a monotonic clock.
        let drained = await TestHelpers.waitUntil({
            node.scheduler.advance(by: NoiseSecurityConstants.messageRateLimitWindow)
            return recorder.sentIDs.count >= expected.count
        }, pollInterval: 0.1)
        #expect(drained)
        await sender._test_drainAllPipelines()
        #expect(recorder.sentIDs.count == expected.count)
        #expect(expected.subtracting(recorder.sentIDs).isEmpty)
        #expect(pendingIDs().isEmpty)
    }

    enum FirstSend: CaseIterable { case live, timer, handshake }

    @Test(arguments: FirstSend.allCases)
    func secureSendRetriesAfterSessionReplacement(firstSend: FirstSend) async throws {
        let rateLimited = firstSend != .live
        let mesh = SimulatedMesh()
        let node = mesh.addNode(nickname: "Sender")
        let sender = node.service
        let receiver = mesh.addNode(nickname: "Receiver").service
        let peer = receiver.myPeerID
        let recorder = SendRecorder()
        sender.eventDelegate = recorder
        let router = MessageRouter(
            transports: [sender],
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )
        sender._test_seedConnectedPeer(peer, nickname: "Receiver")
        func handshake() async throws {
            let one = try receiver._test_noiseInitiateHandshake(with: sender.myPeerID)
            let two = try #require(try sender._test_noiseProcessHandshakeMessage(from: peer, message: one))
            let three = try #require(try receiver._test_noiseProcessHandshakeMessage(from: sender.myPeerID, message: two))
            _ = try sender._test_noiseProcessHandshakeMessage(from: peer, message: three)
            await sender._test_drainAllPipelines()
            try #require(sender.canDeliverSecurely(to: peer))
        }
        try await handshake()
        let original = try #require(sender.noiseService.sessionGeneration(for: peer))
        if rateLimited {
            // Use the real per-peer budget without sending any extra DMs.
            for _ in 0..<NoiseSecurityConstants.maxMessagesPerSecond {
                do { _ = try sender._test_makeEncryptedNoisePacket(Data([0x01]), to: peer) }
                catch NoiseSecurityError.rateLimitExceeded { break }
            }
        }
        let id = "unacknowledged"
        router.sendPrivate("hello", to: peer, recipientNickname: "Receiver", messageID: id)
        await sender._test_drainAllPipelines()
        let parked = sender.onEngine { sender.engine.pendingNoiseSessionQueues.rateLimitedDrains[peer] != nil }
        try #require(parked == rateLimited)
        func queueIsEmpty() -> Bool {
            sender.onEngine {
                var copy = sender.engine.pendingNoiseSessionQueues
                return copy.takePrivateMessages(for: peer).isEmpty
            }
        }
        // The sliding rate window can also defer the replacement session's send.
        func waitForSends(_ count: Int) async -> Bool {
            await TestHelpers.waitUntil({
                node.scheduler.advance(by: NoiseSecurityConstants.messageRateLimitWindow)
                return recorder.sentIDs.count >= count
            }, pollInterval: 0.1)
        }
        if firstSend == .handshake {
            // Let the real sliding window clear but hold the manual timer.
            // A replacement session must drain the DM before that timer runs.
            try await Task.sleep(for: .seconds(NoiseSecurityConstants.messageRateLimitWindow))
            receiver.engine.clearNoiseSession(for: sender.myPeerID)
            try await handshake()
            try #require(sender.noiseService.sessionGeneration(for: peer) != original)
            try #require(queueIsEmpty())
            try #require(recorder.sentIDs == [id])
        }
        try #require(await waitForSends(1))
        let first = try #require(sender.noiseService.sessionGeneration(for: peer))
        try #require(recorder.sentIDs == [id])
        try #require(queueIsEmpty())
        if rateLimited {
            // A delayed callback from the same authentication must not duplicate the drain.
            router.retrySecurePrivateMessagesAfterAuthentication(for: [peer])
            await sender._test_drainAllPipelines()
            #expect(recorder.sentIDs == [id])
            #expect(queueIsEmpty())
        }
        // The receiver starts a new handshake in place. No reconnect, ACK or flush.
        receiver.engine.clearNoiseSession(for: sender.myPeerID)
        try await handshake()
        let second = try #require(sender.noiseService.sessionGeneration(for: peer))
        try #require(second != first && sender.isPeerConnected(peer))
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peer])
        try #require(await waitForSends(2))
        await sender._test_drainAllPipelines()
        #expect(recorder.sentIDs == [id, id])
        #expect(queueIsEmpty())
    }

    @Test(arguments: [false, true])
    func repeatedFlushBeforeHandshake(acknowledged: Bool) async throws {
        let mesh = SimulatedMesh()
        let sender = mesh.addNode(nickname: "Sender").service
        let receiver = mesh.addNode(nickname: "Receiver").service
        let peer = receiver.myPeerID
        let recorder = SendRecorder()
        sender.eventDelegate = recorder
        sender._test_seedConnectedPeer(peer, nickname: "Receiver")
        let router = MessageRouter(
            transports: [sender],
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )
        let id = "first-message"
        router.sendPrivate("hello", to: peer, recipientNickname: "Receiver", messageID: id)
        for _ in 0..<10 { router.flushOutbox(for: peer) }
        sender._test_fenceEngine()
        try #require(!sender.canDeliverSecurely(to: peer))
        if acknowledged {
            let removed = router.markDelivered(id, for: [peer])
            try #require(removed)
        }
        let queued = sender.onEngine { () -> Int in
            var snapshot = sender.engine.pendingNoiseSessionQueues
            return snapshot.takePrivateMessages(for: peer).filter { $0.messageID == id }.count
        }

        mesh.connect(0, 1)
        mesh.announceAll()
        mesh.settleUntil {
            sender.canDeliverSecurely(to: peer) && receiver.canDeliverSecurely(to: sender.myPeerID)
        }
        try #require(sender.canDeliverSecurely(to: peer))
        if !acknowledged {
            let sent = await TestHelpers.waitUntil(
                { recorder.sentIDs.contains(id) },
                timeout: TestConstants.longTimeout
            )
            #expect(sent)
        }
        await sender._test_drainAllPipelines()
        let sends = recorder.sentIDs.filter { $0 == id }.count
        let expected = acknowledged ? 0 : 1
        #expect(queued == expected)
        #expect(sends == expected)
    }
}
