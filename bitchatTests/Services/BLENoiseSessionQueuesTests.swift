import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLENoiseSessionQueuesTests {
    @Test
    func privateMessagesDrainInPeerOrderAndClearOnlyThatPeer() {
        let firstPeer = PeerID(str: "aaaaaaaaaaaaaaaa")
        let secondPeer = PeerID(str: "bbbbbbbbbbbbbbbb")
        var queues = BLENoiseSessionQueues()

        queues.appendPrivateMessage(content: "first", messageID: "m1", for: firstPeer)
        queues.appendPrivateMessage(content: "second", messageID: "m2", for: firstPeer)
        queues.appendPrivateMessage(content: "other", messageID: "m3", for: secondPeer)

        let drained = queues.takePrivateMessages(for: firstPeer)

        #expect(drained == [
            BLEPendingPrivateMessage(content: "first", messageID: "m1"),
            BLEPendingPrivateMessage(content: "second", messageID: "m2")
        ])
        #expect(queues.takePrivateMessages(for: firstPeer).isEmpty)
        #expect(queues.takePrivateMessages(for: secondPeer) == [
            BLEPendingPrivateMessage(content: "other", messageID: "m3")
        ])
    }

    @Test
    func prependPrivateMessagesRestoresFailedMessagesAheadOfNewerOnes() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()

        queues.appendPrivateMessage(content: "new", messageID: "m2", for: peerID)
        queues.prependPrivateMessages([
            BLEPendingPrivateMessage(content: "retry", messageID: "m1")
        ], for: peerID)

        #expect(queues.takePrivateMessages(for: peerID).map(\.messageID) == ["m1", "m2"])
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

    @Test func aFullMediaQueueDropsTheOldestTransfer() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()
        let cap = BLENoiseSessionQueues.maxTypedPayloadsPerPeer
        for index in 0..<cap {
            #expect(queues.appendTypedPayload(Data([UInt8(index & 0xFF)]), transferId: "m-\(index)", for: peerID) == nil)
        }
        let evicted = queues.appendTypedPayload(Data([0xFF]), transferId: "m-new", for: peerID)
        #expect(evicted?.transferId == "m-0")
        let drained = queues.takeTypedPayloads(for: peerID)
        #expect(drained.count == cap)
        #expect(drained.contains(where: { $0.transferId == "m-0" }) == false)
        #expect(drained.last?.transferId == "m-new")
    }

    @Test func aRepeatedControlPayloadDoesNotEvictMedia() {
        let peerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        var queues = BLENoiseSessionQueues()
        let receipt = BLENoisePayloadFactory.readReceipt(originalMessageID: "same")
        #expect(queues.appendTypedPayload(Data([0x01]), transferId: "media", for: peerID) == nil)
        #expect(queues.appendTypedPayload(receipt, for: peerID) == nil)
        #expect(queues.appendTypedPayload(receipt, for: peerID) == nil)
        let drained = queues.takeTypedPayloads(for: peerID)
        #expect(drained.count == 2)
        #expect(drained.contains(where: { $0.transferId == "media" }))
    }
}
