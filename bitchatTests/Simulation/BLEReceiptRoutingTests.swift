import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite(.serialized)
struct BLEReceiptRoutingTests {
    @Test @MainActor
    func twoHopPrivateMessageIsVisibleOnceAndReceiptRetiresDurableOutbox() async throws {
        try await exerciseTwoHopDelivery(withOutage: false)
    }

    @Test @MainActor
    func twoHopBurstSurvivesRelayOutageAndDrainsDurableOutbox() async throws {
        try await exerciseTwoHopDelivery(withOutage: true)
    }

    @MainActor
    private func exerciseTwoHopDelivery(withOutage: Bool) async throws {
        let mesh = makeSerializedReceiptMesh()
        let sender = mesh.addNode(nickname: "sender").service
        let relay = mesh.addNode(nickname: "relay").service
        let recipient = mesh.addNode(nickname: "recipient").service
        let destination = PeerID(hexData: recipient.noiseStaticPublicKeyData())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("outbox.sealed")
        let suite = "BLEReceiptRoutingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        func endpoint(_ service: BLEService, outbox: MessageOutboxStore? = nil) -> ChatViewModel {
            ChatViewModel(
                keychain: service.keychain,
                idBridge: service.idBridge,
                identityManager: service.identityManager,
                transport: SimulatedDMTransport(service),
                userDefaults: defaults,
                readReceiptsDefaults: defaults,
                outboxStore: outbox,
                nostrActivationAllowed: { false }
            )
        }
        func diskOutbox() -> MessageOutboxStore {
            MessageOutboxStore(keychain: sender.keychain, fileURL: file)
        }
        let alice = endpoint(sender, outbox: diskOutbox())
        let carol = endpoint(recipient)
        let receipts = BLEReceiptCapture(forwardingTo: alice)
        sender.eventDelegate = receipts

        // A and C only share B. Give relay jitter and the main-actor event
        // handlers a turn in each round, including the return path of the ACK.
        func advance() async {
            await onReceiptMeshQueue { mesh.advanceTime(by: 1) }
            await sender._test_drainAllPipelines()
            await relay._test_drainAllPipelines()
            await recipient._test_drainAllPipelines()
        }
        await onReceiptMeshQueue {
            mesh.connect(0, 1)
            mesh.connect(1, 2)
            mesh.announceAll()
        }
        for _ in 0..<20 {
            if sender.isPeerReachable(destination) && recipient.isPeerReachable(sender.myPeerID) { break }
            await advance()
        }
        try #require(sender.isPeerReachable(destination))
        try #require(recipient.isPeerReachable(sender.myPeerID))
        try #require(!sender.isPeerConnected(destination))
        try #require(!recipient.isPeerConnected(sender.myPeerID))

        let body = "private message across the relay"
        alice.sendPrivateMessage(body, to: destination)
        let outgoing = try #require(alice.privateMessages(for: destination).first { $0.content == body })
        let id = outgoing.id
        #expect(outgoing.deliveryStatus == .sending)
        await alice.messageRouter.waitForOutboxWrites()
        #expect(diskOutbox().load()[destination]?.map(\.messageID) == [id])
        for _ in 0..<30 {
            if receipts.contains(id, read: false, from: recipient.myPeerID) { break }
            await advance()
        }
        try #require(receipts.contains(id, read: false, from: recipient.myPeerID))
        guard case .delivered? = alice.conversations.deliveryStatus(forMessageID: id) else {
            Issue.record("The recipient's delivery receipt did not update the sender's conversation")
            return
        }
        await alice.messageRouter.waitForOutboxWrites()
        #expect(diskOutbox().load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        var expected = [id: body]
        if withOutage {
            // Keep the established session but cut only the final hop. Frames
            // still reach B. The simulator exercises outbox pressure, not radio buffers.
            await onReceiptMeshQueue { mesh.silence(1, 2) }
            let baseline = mesh.deliveredFrameCount(ofType: .noiseEncrypted)
            let burst = (1...8).map { "relay outage \($0)" }
            for text in burst {
                alice.sendPrivateMessage(text, to: destination)
                let message = try #require(alice.privateMessages(for: destination).first { $0.content == text })
                expected[message.id] = text
            }
            let queued = Set(expected.keys).subtracting([id])
            try #require(queued.count == burst.count)
            await alice.messageRouter.waitForOutboxWrites()
            for _ in 0..<4 { await advance() }
            #expect(mesh.deliveredFrameCount(ofType: .noiseEncrypted) - baseline >= burst.count)
            let retained = diskOutbox().load().values.flatMap { $0.map(\.messageID) }
            #expect(retained.sorted() == queued.sorted())
            #expect(!queued.contains { receipts.contains($0, read: false, from: recipient.myPeerID) })
            #expect(!carol.conversations.conversationsByID.values.flatMap(\.messages).contains { queued.contains($0.id) })

            // Silence emits no CoreBluetooth reconnect callback. Trigger the
            // router's normal retry explicitly while C is still two hops away.
            await onReceiptMeshQueue { mesh.connect(1, 2) }
            alice.messageRouter.flushOutbox(for: destination)
            for _ in 0..<30 {
                if queued.allSatisfy({ receipts.contains($0, read: false, from: recipient.myPeerID) }) { break }
                await advance()
            }
            try #require(!sender.isPeerConnected(destination))
            await alice.messageRouter.waitForOutboxWrites()
            try #require(diskOutbox().load().isEmpty)
            for messageID in queued {
                #expect(receipts.contains(messageID, read: false, from: recipient.myPeerID))
                guard case .delivered? = alice.conversations.deliveryStatus(forMessageID: messageID) else {
                    Issue.record("Missing delivery status for \(messageID) after the two-hop retry")
                    continue
                }
            }
        }

        // A direct link appears after the relayed receipt. Neither the new
        // connection nor late retry callbacks for either alias may resend.
        await onReceiptMeshQueue {
            mesh.connect(0, 2)
            mesh.announceAll()
        }
        for _ in 0..<20 {
            await advance()
            if sender.isPeerConnected(destination) { break }
        }
        try #require(sender.isPeerConnected(destination))
        alice.messageRouter.flushOutbox(for: recipient.myPeerID)
        alice.messageRouter.retrySecurePrivateMessagesAfterAuthentication(for: [destination, recipient.myPeerID])
        for _ in 0..<5 { await advance() }
        let received = carol.conversations.conversationsByID.values
            .flatMap(\.messages)
            .filter { expected[$0.id] != nil || expected.values.contains($0.content) }
        #expect(received.map(\.id).sorted() == expected.keys.sorted())
        for message in received {
            #expect(message.content == expected[message.id])
            #expect(message.isPrivate)
            #expect(message.senderPeerID?.toShort() == sender.myPeerID)
        }
        #expect(receipts.count(id, read: false, from: recipient.myPeerID) == 1)
        #expect(diskOutbox().load().isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func establishedSessionDeliversReceipt(fullKey: Bool, readReceipt: Bool) async throws {
        let (mesh, a, b) = await onReceiptMeshQueue {
            let mesh = makeSerializedReceiptMesh()
            let a = mesh.addNode(nickname: "receipt-alpha")
            let b = mesh.addNode(nickname: "receipt-beta")
            mesh.connect(0, 1)
            mesh.announceAll()
            mesh.settleUntil {
                a.service.canDeliverSecurely(to: b.service.myPeerID)
                    && b.service.canDeliverSecurely(to: a.service.myPeerID)
            }
            return (mesh, a, b)
        }
        let full = PeerID(hexData: b.service.noiseStaticPublicKeyData())
        #expect(full.toShort() == b.service.myPeerID)
        let destination = fullKey ? full : b.service.myPeerID
        #expect(a.service.isPeerReachable(destination))
        #expect(a.service.canDeliverSecurely(to: destination))
        let capture = BLEReceiptCapture()
        b.service.eventDelegate = capture
        let id = "synthetic-established-receipt"
        if readReceipt {
            let handedOff = await MainActor.run {
                let router = MessageRouter(
                    transports: [a.service],
                    courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
                )
                return router.sendReadReceipt(
                    ReadReceipt(originalMessageID: id, readerID: a.service.myPeerID, readerNickname: "receipt-alpha"),
                    to: destination
                )
            }
            #expect(handedOff)
        } else {
            a.service.sendDeliveryAck(for: id, to: destination)
        }
        let received = await pumpReceiptMesh(mesh) { capture.contains(id, read: readReceipt, from: a.service.myPeerID) }
        #expect(received, "Receipt must reach the other service through its Noise receive handler")
    }

    @Test(arguments: [false, true], [false, true])
    func queuedReceiptDrainsAfterHandshake(fullKey: Bool, readReceipt: Bool) async throws {
        let (mesh, a, b) = await onReceiptMeshQueue {
            let mesh = makeSerializedReceiptMesh()
            let a = mesh.addNode(nickname: "queued-alpha")
            let b = mesh.addNode(nickname: "queued-beta")
            return (mesh, a, b)
        }
        let full = PeerID(hexData: b.service.noiseStaticPublicKeyData())
        #expect(full.toShort() == b.service.myPeerID)
        let destination = fullKey ? full : b.service.myPeerID
        #expect(!a.service.canDeliverSecurely(to: destination))
        let capture = BLEReceiptCapture()
        b.service.eventDelegate = capture
        let id = "synthetic-queued-receipt"
        if readReceipt {
            a.service.sendReadReceipt(
                ReadReceipt(originalMessageID: id, readerID: a.service.myPeerID, readerNickname: "queued-alpha"),
                to: destination
            )
        } else {
            a.service.sendDeliveryAck(for: id, to: destination)
        }
        await onReceiptMeshQueue { mesh.pump() }
        #expect(!capture.contains(id, read: readReceipt, from: a.service.myPeerID))
        await onReceiptMeshQueue {
            mesh.connect(0, 1)
            mesh.announceAll()
            mesh.settleUntil {
                a.service.canDeliverSecurely(to: b.service.myPeerID)
                    && b.service.canDeliverSecurely(to: a.service.myPeerID)
            }
        }
        #expect(a.service.canDeliverSecurely(to: destination))
        #expect(b.service.canDeliverSecurely(to: a.service.myPeerID))
        let received = await pumpReceiptMesh(mesh) { capture.contains(id, read: readReceipt, from: a.service.myPeerID) }
        #expect(received, "Queued receipt must drain when the real peer session establishes")
    }

    @Test @MainActor
    func unreachableBLEPreservesFullKeyForAlternateTransport() {
        let keychain = MockKeychain()
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        let fullKey = PeerID(hexData: Data(repeating: 0x42, count: 32))
        let alternate = MockTransport()
        alternate.reachablePeers.insert(fullKey)
        let router = MessageRouter(transports: [ble, alternate])
        let receipt = ReadReceipt(originalMessageID: "alternate-receipt", readerID: ble.myPeerID, readerNickname: "reader")
        #expect(!ble.isPeerReachable(fullKey))
        #expect(router.sendReadReceipt(receipt, to: fullKey))
        #expect(alternate.sentReadReceipts.count == 1)
        #expect(alternate.sentReadReceipts.first?.peerID == fullKey)
    }
}

private final class BLEReceiptCapture: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var receipts: [(String, Bool, PeerID)] = []
    private let forwardingTo: TransportEventDelegate?

    init(forwardingTo: TransportEventDelegate? = nil) {
        self.forwardingTo = forwardingTo
    }

    func didReceiveTransportEvent(_ event: TransportEvent) {
        forwardingTo?.didReceiveTransportEvent(event)
        guard case let .noisePayloadReceived(peerID, type, payload, _) = event,
              type == .readReceipt || type == .delivered,
              let id = String(data: payload, encoding: .utf8) else { return }
        lock.lock()
        receipts.append((id, type == .readReceipt, peerID))
        lock.unlock()
    }
    func contains(_ id: String, read: Bool, from peerID: PeerID) -> Bool {
        count(id, read: read, from: peerID) > 0
    }
    func count(_ id: String, read: Bool, from peerID: PeerID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return receipts.filter { $0.0 == id && $0.1 == read && $0.2 == peerID }.count
    }
}

private func onReceiptMeshQueue<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: operation())
        }
    }
}

@MainActor
private func pumpReceiptMesh(_ mesh: SimulatedMesh, until condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(TestConstants.settleTimeout)
    repeat {
        await onReceiptMeshQueue { mesh.pump() }
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    } while Date() < deadline
    return condition()
}

private func makeSerializedReceiptMesh() -> SimulatedMesh {
    SimulatedMesh(packetTransform: { packet in
        do {
            let data = try #require(packet.toBinaryData(
                padding: BLEOutboundPacketPolicy.padsBLEFrame(for: packet.type)
            ))
            let decoded: BitchatPacket = try #require(BitchatPacket.from(data))
            return decoded
        } catch {
            return nil
        }
    })
}
