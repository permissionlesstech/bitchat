//
// BLESourceRouteWaitTests.swift
// bitchatTests
//
// Which routed sends wait for an answer from the recipient, and what ends
// the wait.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLESourceRouteWaitTests {
    private let hop = PeerID(str: "1111222233334444")
    private let destination = PeerID(str: "aaaabbbbccccdddd")

    /// A service that knows the v2 path me → hop → destination. The health
    /// cache reads the system clock; a zero window makes a routed send that
    /// is still unanswered at the next routing decision count as failed.
    private func makeService() throws -> BLEService {
        let keychain = MockKeychain()
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        let hopData = try #require(hop.routingData)
        let destinationData = try #require(destination.routingData)
        ble.meshTopology.recordObservedVersion(2, for: ble.myPeerIDData)
        ble.meshTopology.recordObservedVersion(2, for: hopData)
        ble.meshTopology.recordObservedVersion(2, for: destinationData)
        ble.meshTopology.updateNeighbors(for: ble.myPeerIDData, neighbors: [hopData])
        ble.meshTopology.updateNeighbors(for: hopData, neighbors: [ble.myPeerIDData, destinationData])
        ble.meshTopology.updateNeighbors(for: destinationData, neighbors: [hopData])
        ble.onEngine {
            ble.engine.sourceRouteFailures = BLESourceRouteFailureCache(config: .init(
                confirmationWindowSeconds: 0,
                suppressionSeconds: TestConstants.unlosableInterval
            ))
        }
        return ble
    }

    private func packet(_ type: MessageType, from ble: BLEService, timestamp: UInt64) -> BitchatPacket {
        BitchatPacket(
            type: type.rawValue,
            senderID: ble.myPeerIDData,
            recipientID: destination.routingData,
            timestamp: timestamp,
            payload: Data("opaque".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
    }

    private func isRouted(_ packet: BitchatPacket) -> Bool {
        packet.route?.isEmpty == false
    }

    @Test func routedPrivateMessageFallsBackWhenItsReceiptIsMissing() throws {
        let ble = try makeService()

        let first = ble.applyRouteIfAvailable(
            packet(.noiseEncrypted, from: ble, timestamp: 1),
            to: destination,
            receiptMessageID: "first"
        )
        #expect(isRouted(first))

        let second = ble.applyRouteIfAvailable(
            packet(.noiseEncrypted, from: ble, timestamp: 2),
            to: destination,
            receiptMessageID: "second"
        )
        #expect(!isRouted(second))
    }

    @Test func routedHandshakeFallsBackWhenTheHandshakeDoesNotComplete() throws {
        let ble = try makeService()

        #expect(isRouted(ble.applyRouteIfAvailable(packet(.noiseHandshake, from: ble, timestamp: 1), to: destination)))
        #expect(!isRouted(ble.applyRouteIfAvailable(packet(.noiseHandshake, from: ble, timestamp: 2), to: destination)))
    }

    @Test func completedHandshakeKeepsTheRoute() throws {
        let ble = try makeService()

        #expect(isRouted(ble.applyRouteIfAvailable(packet(.noiseHandshake, from: ble, timestamp: 1), to: destination)))
        ble.onEngine { ble.engine.sourceRouteFailures.stopAwaiting(.handshake, from: destination) }
        #expect(isRouted(ble.applyRouteIfAvailable(packet(.noiseHandshake, from: ble, timestamp: 2), to: destination)))
    }

    /// The side that starts a handshake completes it by writing the last
    /// message. That ends the wait for the message before it and leaves the
    /// last one unanswered.
    @Test func lastHandshakeMessageFallsBackWithoutSessionTraffic() throws {
        let ble = try makeService()

        let last = ble.applyRouteIfAvailable(
            packet(.noiseHandshake, from: ble, timestamp: 1),
            to: destination,
            completesHandshake: true
        )
        #expect(isRouted(last))
        ble.onEngine { ble.engine.sourceRouteFailures.stopAwaiting(.handshake, from: destination) }
        #expect(!isRouted(ble.applyRouteIfAvailable(packet(.noiseEncrypted, from: ble, timestamp: 2), to: destination)))
    }

    @Test func sessionTrafficKeepsTheRouteAfterTheLastHandshakeMessage() throws {
        let ble = try makeService()

        let last = ble.applyRouteIfAvailable(
            packet(.noiseHandshake, from: ble, timestamp: 1),
            to: destination,
            completesHandshake: true
        )
        #expect(isRouted(last))
        ble.onEngine { ble.engine.sourceRouteFailures.stopAwaiting(.sessionTraffic, from: destination) }
        #expect(isRouted(ble.applyRouteIfAvailable(packet(.noiseEncrypted, from: ble, timestamp: 2), to: destination)))
    }

    /// Receipts and voice frames get no answer, and a file's receipt comes
    /// only after the whole transfer. If they started a wait, every one of
    /// them would end in a flood.
    @Test func routedSendsWithoutAnAnswerStartNoWait() throws {
        let ble = try makeService()

        for timestamp in UInt64(1)...3 {
            let routed = ble.applyRouteIfAvailable(
                packet(.noiseEncrypted, from: ble, timestamp: timestamp),
                to: destination
            )
            #expect(isRouted(routed))
        }
    }

    /// The outbox retires a message when its receipt arrived over another
    /// transport. That ends the wait and leaves the route in use.
    @Test func messageRetiredByTheOutboxEndsTheWait() throws {
        let ble = try makeService()

        let first = ble.applyRouteIfAvailable(
            packet(.noiseEncrypted, from: ble, timestamp: 1),
            to: destination,
            receiptMessageID: "first"
        )
        #expect(isRouted(first))
        ble.cancelPendingPrivateMessage("first", for: destination)
        ble._test_fenceEngine()

        let second = ble.applyRouteIfAvailable(
            packet(.noiseEncrypted, from: ble, timestamp: 2),
            to: destination,
            receiptMessageID: "second"
        )
        #expect(isRouted(second))
    }

    /// A favorite notice has no outbox entry. Its receipt can come over
    /// another transport, and it still ends the wait. A receipt from another
    /// peer does not.
    @Test(arguments: [true, false])
    @MainActor
    func receiptForAMessageOutsideTheOutboxEndsTheWait(fromTheRecipient: Bool) throws {
        let ble = try makeService()
        let router = MessageRouter(transports: [ble])

        let notice = ble.applyRouteIfAvailable(
            packet(.noiseEncrypted, from: ble, timestamp: 1),
            to: destination,
            receiptMessageID: "notice"
        )
        #expect(isRouted(notice))
        router.markDelivered("notice", from: [fromTheRecipient ? destination : hop])
        ble._test_fenceEngine()

        let next = ble.applyRouteIfAvailable(
            packet(.noiseEncrypted, from: ble, timestamp: 2),
            to: destination,
            receiptMessageID: "next"
        )
        #expect(isRouted(next) == fromTheRecipient)
    }
}
