import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("BLE receive pipeline tests")
struct BLEReceivePipelineTests {
    @Test("context includes sender, type-scoped message ID, and logging policy")
    func contextBuildsTypeScopedMessageID() {
        let sender = PeerID(str: "1122334455667788")
        let local = PeerID(str: "8877665544332211")
        let packet = makePacket(type: .message, sender: sender, timestamp: 1234)

        let context = BLEReceivePipeline.context(for: packet, localPeerID: local)

        #expect(context.senderID == sender)
        // The message ID includes a content digest so distinct packets sharing a
        // sender/timestamp(ms)/type are not collapsed as duplicates.
        let digest = packet.relayInvariantDigestHex(bytes: 8)
        #expect(digest.count == 16)
        #expect(context.messageID == "\(sender)-1234-\(MessageType.message.rawValue)-\(digest)")
        #expect(context.messageType == .message)
        #expect(context.shouldDeduplicate)
        #expect(context.logsHandlingDetails)
    }

    @Test("a copy that changes an authenticated field is not a duplicate")
    func copyWithAChangedAuthenticatedFieldGetsItsOwnMessageID() {
        let sender = Data(hexString: "1122334455667788") ?? Data()
        let recipient = Data(hexString: "8877665544332211") ?? Data()
        let hop = Data(hexString: "0102030405060708") ?? Data()
        func packet(
            recipientID: Data? = recipient,
            payload: Data = Data("payload".utf8),
            signature: Data? = Data(repeating: 0x5A, count: 64),
            ttl: UInt8 = 7,
            version: UInt8 = 2,
            route: [Data]? = [hop],
            isRSR: Bool = false
        ) -> BitchatPacket {
            BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: sender,
                recipientID: recipientID,
                timestamp: 1234,
                payload: payload,
                signature: signature,
                ttl: ttl,
                version: version,
                route: route,
                isRSR: isRSR
            )
        }
        let original = BLEIngressLinkRegistry.messageID(for: packet())

        var lastSignatureByteFlipped = Data(repeating: 0x5A, count: 64)
        lastSignatureByteFlipped[63] ^= 0x01
        let forgeries = [
            packet(signature: nil),
            packet(signature: lastSignatureByteFlipped),
            packet(recipientID: nil),
            packet(recipientID: Data(repeating: 0xFF, count: 8)),
            packet(recipientID: hop),
            packet(payload: Data("payloae".utf8)),
            packet(version: 1),
            packet(route: nil),
            packet(route: []),
            packet(route: [recipient]),
            // The same bytes split differently across two fields.
            packet(recipientID: nil, payload: recipient + Data("payload".utf8))
        ]
        for forgery in forgeries {
            #expect(BLEIngressLinkRegistry.messageID(for: forgery) != original)
        }
        #expect(Set(forgeries.map { BLEIngressLinkRegistry.messageID(for: $0) }).count == forgeries.count)

        // Relays change the hop count and the sync-replay flag; nothing signs them.
        #expect(BLEIngressLinkRegistry.messageID(for: packet(ttl: 1)) == original)
        #expect(BLEIngressLinkRegistry.messageID(for: packet(isRSR: true)) == original)
    }

    @Test("fragments and self sync replays bypass global deduplication")
    func contextBypassesDeduplicationForFragmentsAndSelfSyncReplay() {
        let local = PeerID(str: "1122334455667788")
        let remote = PeerID(str: "8877665544332211")

        let fragment = BLEReceivePipeline.context(
            for: makePacket(type: .fragment, sender: remote),
            localPeerID: local
        )
        var rsrSelfReplayPacket = makePacket(type: .message, sender: local, ttl: 0)
        rsrSelfReplayPacket.isRSR = true
        let selfReplay = BLEReceivePipeline.context(
            for: rsrSelfReplayPacket,
            localPeerID: local
        )
        let nonRSRZeroTTLSelf = BLEReceivePipeline.context(
            for: makePacket(type: .message, sender: local, ttl: 0),
            localPeerID: local
        )

        #expect(!fragment.shouldDeduplicate)
        #expect(!selfReplay.shouldDeduplicate)
        #expect(nonRSRZeroTTLSelf.shouldDeduplicate)
    }

    @Test("dense duplicate traffic cancels pending relays but sparse traffic does not")
    func duplicateRelayCancellationUsesGraphDensity() {
        #expect(!BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: 2))
        #expect(BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: 3))
    }

    @Test("relay decision maps packet context and suppresses local recipient traffic")
    func relayDecisionSuppressesLocalRecipientTraffic() {
        let sender = PeerID(str: "1122334455667788")
        let local = PeerID(str: "8877665544332211")
        let packet = makePacket(
            type: .noiseEncrypted,
            sender: sender,
            recipient: local,
            ttl: 7
        )

        let decision = BLEReceivePipeline.relayDecision(
            for: packet,
            senderID: sender,
            localPeerID: local,
            degree: 3,
            highDegreeThreshold: TransportConfig.bleHighDegreeThreshold
        )

        #expect(!decision.shouldRelay)
    }

    @Test("relay decision treats 8-byte 0xFF recipient sentinel as broadcast")
    func relayDecisionTreatsBroadcastSentinelAsBroadcastNotDirected() {
        let sender = PeerID(str: "1122334455667788")
        let local = PeerID(str: "8877665544332211")
        let sentinelPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: Data(repeating: 0xFF, count: 8),
            timestamp: 1,
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: 7
        )

        // With high degree (>= highDegreeThreshold), directed packets always
        // relay with p=1.0, while broadcast packets use probabilistic dense
        // relay and TTL capping. Run enough trials to confirm the broadcast
        // sentinel is classified as broadcast (at least one skip or capped TTL).
        var sawBroadcastBehavior = false
        for _ in 0..<200 {
            let decision = BLEReceivePipeline.relayDecision(
                for: sentinelPacket,
                senderID: sender,
                localPeerID: local,
                degree: 10,
                highDegreeThreshold: 6
            )
            if !decision.shouldRelay || decision.newTTL < 6 {
                sawBroadcastBehavior = true
                break
            }
        }
        #expect(sawBroadcastBehavior)
    }

    @Test("recent traffic tracker prunes by count and time window")
    func recentTrafficTrackerPrunesByCountAndWindow() {
        var tracker = BLERecentTrafficTracker()
        let now = Date(timeIntervalSince1970: 1_000)

        tracker.recordPacket(at: now.addingTimeInterval(-TransportConfig.bleRecentPacketWindowSeconds - 1))
        #expect(!tracker.hasTraffic(within: TransportConfig.bleRecentPacketWindowSeconds, now: now))

        for index in 0...TransportConfig.bleRecentPacketWindowMaxCount {
            tracker.recordPacket(at: now.addingTimeInterval(Double(index) * 0.001))
        }

        #expect(tracker.count == TransportConfig.bleRecentPacketWindowMaxCount)
        #expect(tracker.hasTraffic(within: 1.0, now: now.addingTimeInterval(0.1)))

        tracker.removeAll()
        #expect(tracker.count == 0)
    }

    private func makePacket(
        type: MessageType,
        sender: PeerID,
        recipient: PeerID? = nil,
        timestamp: UInt64 = 1,
        ttl: UInt8 = 7
    ) -> BitchatPacket {
        BitchatPacket(
            type: type.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: recipient.flatMap { Data(hexString: $0.id) },
            timestamp: timestamp,
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: ttl
        )
    }
}
