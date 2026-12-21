import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("BLE scheduled relay store tests")
struct BLEScheduledRelayStoreTests {
    @Test("schedule tracks relay count and remove returns work item")
    func scheduleAndRemove() {
        var store = BLEScheduledRelayStore()
        let first = DispatchWorkItem {}
        let second = DispatchWorkItem {}

        let admittedFirst = store.schedule(first, messageID: "one")
        let admittedSecond = store.schedule(second, messageID: "two")
        #expect(admittedFirst)
        #expect(admittedSecond)

        #expect(store.count == 2)
        #expect(!store.isEmpty)
        let removed = store.remove(messageID: "one")
        #expect(removed.map { $0 === first } == true)
        #expect(store.count == 1)
        let missing = store.remove(messageID: "missing")
        #expect(missing == nil)
    }

    @Test("cancel removes and cancels a scheduled relay")
    func cancelScheduledRelay() {
        var store = BLEScheduledRelayStore()
        let workItem = DispatchWorkItem {}

        let admitted = store.schedule(workItem, messageID: "relay")
        #expect(admitted)
        #expect(store.contains(messageID: "relay"))
        #expect(!store.contains(messageID: "missing"))

        let didCancel = store.cancel(messageID: "relay")
        #expect(didCancel)
        #expect(!store.contains(messageID: "relay"))
        #expect(workItem.isCancelled)
        #expect(store.isEmpty)
        let didCancelAgain = store.cancel(messageID: "relay")
        #expect(!didCancelAgain)
    }

    @Test("cancel all cancels every scheduled relay")
    func cancelAllScheduledRelays() {
        var store = BLEScheduledRelayStore()
        let first = DispatchWorkItem {}
        let second = DispatchWorkItem {}

        let admittedFirst = store.schedule(first, messageID: "first")
        let admittedSecond = store.schedule(second, messageID: "second")
        #expect(admittedFirst)
        #expect(admittedSecond)
        store.cancelAll()

        #expect(first.isCancelled)
        #expect(second.isCancelled)
        #expect(store.isEmpty)
    }

    @Test("rescheduling an existing messageID cancels prior work item without evicting others")
    func reschedulingExistingIDReplacesInPlace() {
        var store = BLEScheduledRelayStore(maxCapacity: 2)
        let first = DispatchWorkItem {}
        let second = DispatchWorkItem {}
        let replacement = DispatchWorkItem {}

        let admittedA = store.schedule(first, messageID: "a", priority: .low)
        let admittedB = store.schedule(second, messageID: "b", priority: .high)
        let replacedA = store.schedule(replacement, messageID: "a", priority: .normal)
        #expect(admittedA)
        #expect(admittedB)
        #expect(replacedA)

        #expect(store.count == 2)
        #expect(first.isCancelled)
        #expect(!second.isCancelled)
        #expect(!replacement.isCancelled)
    }

    @Test("broadcast flood beyond 512 capacity evicts oldest broadcasts while preserving Noise handshakes and directed DMs")
    func overCapacityPreservesHighAndNormalPriorityRelays() {
        var store = BLEScheduledRelayStore()
        let handshake = DispatchWorkItem {}
        let directedDM = DispatchWorkItem {}

        let admittedHandshake = store.schedule(handshake, messageID: "noise-handshake", priority: .high)
        let admittedDM = store.schedule(directedDM, messageID: "directed-dm", priority: .normal)
        #expect(admittedHandshake)
        #expect(admittedDM)

        var broadcasts: [DispatchWorkItem] = []
        let broadcastCount = BLEScheduledRelayStore.defaultCapacity + 64
        for index in 0..<broadcastCount {
            let item = DispatchWorkItem {}
            broadcasts.append(item)
            let admittedBroadcast = store.schedule(item, messageID: "broadcast-\(index)", priority: .low)
            #expect(admittedBroadcast)
        }

        #expect(store.count == BLEScheduledRelayStore.defaultCapacity)
        #expect(!handshake.isCancelled)
        #expect(!directedDM.isCancelled)
        let removedHandshake = store.remove(messageID: "noise-handshake")
        let removedDM = store.remove(messageID: "directed-dm")
        #expect(removedHandshake.map { $0 === handshake } == true)
        #expect(removedDM.map { $0 === directedDM } == true)

        // Oldest broadcasts were evicted FIFO; newest broadcasts remain active.
        let expectedEvicted = broadcastCount - (BLEScheduledRelayStore.defaultCapacity - 2)
        for index in 0..<expectedEvicted {
            #expect(broadcasts[index].isCancelled)
        }
        for index in expectedEvicted..<broadcastCount {
            #expect(!broadcasts[index].isCancelled)
        }
    }

    @Test("low-priority relay is rejected when all slots hold higher-priority relays")
    func lowPriorityRejectedWhenFilledWithHigherPriority() {
        var store = BLEScheduledRelayStore(maxCapacity: 2)
        let handshake = DispatchWorkItem {}
        let directed = DispatchWorkItem {}
        let broadcast = DispatchWorkItem {}

        let admittedHS = store.schedule(handshake, messageID: "hs", priority: .high)
        let admittedDM = store.schedule(directed, messageID: "dm", priority: .normal)
        #expect(admittedHS)
        #expect(admittedDM)

        // Low-priority broadcast cannot displace normal or high priority relays.
        let admittedBroadcast = store.schedule(broadcast, messageID: "bcast", priority: .low)
        #expect(!admittedBroadcast)
        #expect(broadcast.isCancelled)
        #expect(!handshake.isCancelled)
        #expect(!directed.isCancelled)
        #expect(store.count == 2)

        // A high-priority handshake displaces the oldest lower-priority (normal) relay,
        // without wiping out the other high-priority relay.
        let handshake2 = DispatchWorkItem {}
        let admittedHS2 = store.schedule(handshake2, messageID: "hs-2", priority: .high)
        #expect(admittedHS2)
        #expect(directed.isCancelled)
        #expect(!handshake.isCancelled)
        #expect(!handshake2.isCancelled)
        #expect(store.count == 2)
    }

    @Test("BLEReceivePipeline classifies handshake, directed, and broadcast relay priorities")
    func relayPriorityClassification() {
        let sender = Data(repeating: 0x11, count: 8)
        let recipient = Data(repeating: 0x22, count: 8)
        let broadcastRecipient = Data(repeating: 0xFF, count: 8)

        func packet(_ type: MessageType, recipientID: Data?) -> BitchatPacket {
            BitchatPacket(
                type: type.rawValue,
                senderID: sender,
                recipientID: recipientID,
                timestamp: 1,
                payload: Data([0x01]),
                signature: nil,
                ttl: 5
            )
        }

        #expect(BLEReceivePipeline.relayPriority(for: packet(.noiseHandshake, recipientID: recipient)) == .high)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.noiseEncrypted, recipientID: recipient)) == .normal)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.fragment, recipientID: recipient)) == .normal)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.courierEnvelope, recipientID: recipient)) == .normal)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.ping, recipientID: recipient)) == .normal)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.pong, recipientID: recipient)) == .normal)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.nostrCarrier, recipientID: recipient)) == .normal)

        #expect(BLEReceivePipeline.relayPriority(for: packet(.message, recipientID: nil)) == .low)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.announce, recipientID: nil)) == .low)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.fragment, recipientID: broadcastRecipient)) == .low)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.voiceFrame, recipientID: nil)) == .low)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.noiseHandshake, recipientID: broadcastRecipient)) == .low)
        #expect(BLEReceivePipeline.relayPriority(for: packet(.noiseEncrypted, recipientID: nil)) == .low)
    }
}
