import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLEOutboundLinkPlannerTests {
    @Test
    func recipientIDSuppliesDirectedHintAndUsesAllAvailableLinks() throws {
        let recipient = PeerID(str: "1122334455667788")
        let packet = makePacket(type: .noiseEncrypted, recipient: recipient)

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 32,
            peripheralIDs: ["p1", "p2"],
            peripheralWriteLimits: [128, 128],
            centralIDs: ["c1"],
            centralNotifyLimits: [128],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: nil
        )

        #expect(plan.directedPeerHint == recipient)
        #expect(plan.fragmentChunkSize == nil)
        #expect(plan.selectedLinks.peripheralIDs == Set(["p1", "p2"]))
        #expect(plan.selectedLinks.centralIDs == Set(["c1"]))
        #expect(!plan.shouldSpoolDirectedPacket)
    }

    @Test
    func oversizedNonFragmentPacketPlansFragmentationFromSmallestLinkLimit() {
        let packet = makePacket(type: .message)
        let smallestLimit = 96

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 160,
            peripheralIDs: ["p1"],
            peripheralWriteLimits: [128],
            centralIDs: ["c1"],
            centralNotifyLimits: [smallestLimit],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: nil
        )

        #expect(plan.fragmentChunkSize == BLEOutboundPacketPolicy.fragmentChunkSize(forLinkLimit: smallestLimit))
        #expect(plan.selectedLinks.peripheralIDs == Set(["p1"]))
        #expect(plan.selectedLinks.centralIDs == Set(["c1"]))
        #expect(!plan.shouldSpoolDirectedPacket)
    }

    /// A BLE attribute value holds at most 512 bytes. A link with an MTU of
    /// 517 reports 514, and one with an MTU of 527 reports 524.
    @Test(arguments: [(182, 182), (512, 512), (513, 512), (514, 512), (524, 512)])
    func framesFitTheLinkAndTheAttributeMaximum(linkLimit: Int, frameLimit: Int) throws {
        let recipient = PeerID(str: "1122334455667788")

        for notifies in [false, true] {
            func plan(for packet: BitchatPacket, dataCount: Int) -> BLEOutboundLinkPlan {
                BLEOutboundLinkPlanner.plan(
                    packet: packet,
                    dataCount: dataCount,
                    peripheralIDs: notifies ? [] : ["p1"],
                    peripheralWriteLimits: notifies ? [] : [linkLimit],
                    centralIDs: notifies ? ["c1"] : [],
                    centralNotifyLimits: notifies ? [linkLimit] : [],
                    ingressRecord: nil,
                    excludedLinks: [],
                    directedOnlyPeer: recipient
                )
            }

            let fitting = try makeDirectedPacket(frameBytes: frameLimit, recipient: recipient)
            #expect(plan(for: fitting, dataCount: frameLimit).fragmentChunkSize == nil)

            let tooLong = try makeDirectedPacket(frameBytes: frameLimit + 1, recipient: recipient)
            let chunk = try #require(plan(for: tooLong, dataCount: frameLimit + 1).fragmentChunkSize)
            let cut = try #require(BLEOutboundFragmentPlanner.makePlan(
                packet: tooLong,
                pad: false,
                maxChunk: chunk,
                directedPeer: recipient,
                defaultChunkSize: TransportConfig.bleDefaultFragmentSize,
                bleMaxMTU: 512
            ))
            let frames = try cut.fragmentPackets.map { try #require($0.toBinaryData(padding: false)) }
            #expect(frames.map(\.count).max() == frameLimit)
        }
    }

    @Test
    func oversizedDirectedCourierDoesNotUseUnrelatedPeersMTUAsHandoffSuccess() {
        let recipient = PeerID(str: "1122334455667788")
        let unrelated = PeerID(str: "8877665544332211")
        let packet = makePacket(type: .courierEnvelope, recipient: recipient)

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 512,
            peripheralIDs: ["unrelated-link"],
            peripheralWriteLimits: [64],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            peripheralPeerBindings: ["unrelated-link": unrelated],
            directedOnlyPeer: recipient,
            requireDirectPeerLink: true
        )

        #expect(plan.directedPeerHint == recipient)
        #expect(plan.fragmentChunkSize == nil)
        #expect(plan.selectedLinks.peripheralIDs.isEmpty)
        #expect(plan.selectedLinks.centralIDs.isEmpty)
        #expect(!plan.shouldSpoolDirectedPacket)
    }

    @Test
    func fragmentPacketsBypassFragmentationPlanning() {
        let packet = makePacket(type: .fragment)

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 512,
            peripheralIDs: ["p1"],
            peripheralWriteLimits: [64],
            centralIDs: ["c1"],
            centralNotifyLimits: [64],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: nil
        )

        #expect(plan.fragmentChunkSize == nil)
        #expect(plan.selectedLinks.peripheralIDs == Set(["p1"]))
        #expect(plan.selectedLinks.centralIDs == Set(["c1"]))
    }

    @Test
    func directedEncryptedPacketSpoolsWhenNoLinksAreAvailable() {
        let recipient = PeerID(str: "1122334455667788")
        let packet = makePacket(type: .noiseEncrypted, recipient: recipient)

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 32,
            peripheralIDs: [],
            peripheralWriteLimits: [],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: recipient
        )

        #expect(plan.directedPeerHint == recipient)
        #expect(plan.shouldSpoolDirectedPacket)
    }

    @Test
    func bridgeCourierPacketDoesNotTurnProcessLocalSpoolIntoHandoffSuccess() {
        let recipient = PeerID(str: "1122334455667788")
        let packet = makePacket(type: .courierEnvelope, recipient: recipient)

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 32,
            peripheralIDs: [],
            peripheralWriteLimits: [],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: recipient
        )

        #expect(plan.selectedLinks.peripheralIDs.isEmpty)
        #expect(plan.selectedLinks.centralIDs.isEmpty)
        #expect(!plan.shouldSpoolDirectedPacket)
    }

    @Test
    func publicBroadcastDoesNotSpoolWhenNoLinksAreAvailable() {
        let packet = makePacket(type: .message)

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 32,
            peripheralIDs: [],
            peripheralWriteLimits: [],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: nil
        )

        #expect(plan.directedPeerHint == nil)
        #expect(!plan.shouldSpoolDirectedPacket)
    }

    @Test
    func directAnnounceBypassesDuplicateLinkCollapseButRelayedAnnounceDoesNot() {
        let peer = PeerID(str: "1122334455667788")
        let bindings: [String: PeerID] = ["p1": peer, "p2": peer]

        let direct = BLEOutboundLinkPlanner.plan(
            packet: makePacket(type: .announce),
            dataCount: 32,
            peripheralIDs: ["p1", "p2"],
            peripheralWriteLimits: [128, 128],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            peripheralPeerBindings: bindings,
            preferredPeripheralPerPeer: [peer: "p1"],
            directedOnlyPeer: nil
        )
        // A direct announce is the link-binding packet: it must reach every
        // live link, including a peer's duplicate connections.
        #expect(direct.selectedLinks.peripheralIDs == Set(["p1", "p2"]))

        let relayed = BLEOutboundLinkPlanner.plan(
            packet: makePacket(type: .announce, ttl: TransportConfig.messageTTLDefault - 1),
            dataCount: 32,
            peripheralIDs: ["p1", "p2"],
            peripheralWriteLimits: [128, 128],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            peripheralPeerBindings: bindings,
            preferredPeripheralPerPeer: [peer: "p1"],
            directedOnlyPeer: nil
        )
        // Relayed announces keep the per-peer collapse (relay hygiene).
        #expect(relayed.selectedLinks.peripheralIDs == Set(["p1"]))
    }

    @Test
    func broadcastSentinelRecipientDoesNotProduceDirectedPeerHint() {
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: "8877665544332211") ?? Data(),
            recipientID: Data(repeating: 0xFF, count: 8),
            timestamp: 1234,
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )

        let plan = BLEOutboundLinkPlanner.plan(
            packet: packet,
            dataCount: 32,
            peripheralIDs: [],
            peripheralWriteLimits: [],
            centralIDs: [],
            centralNotifyLimits: [],
            ingressRecord: nil,
            excludedLinks: [],
            directedOnlyPeer: nil
        )

        #expect(plan.directedPeerHint == nil)
        #expect(!plan.shouldSpoolDirectedPacket)
    }

    /// Random bytes do not compress, so the frame keeps the wanted size.
    private func makeDirectedPacket(frameBytes: Int, recipient: PeerID) throws -> BitchatPacket {
        let header = BinaryProtocol.v1HeaderSize + BinaryProtocol.senderIDSize + BinaryProtocol.recipientIDSize
        let packet = makePacket(
            type: .noiseEncrypted,
            recipient: recipient,
            payload: Data((0..<(frameBytes - header)).map { _ in UInt8.random(in: 0...255) })
        )
        try #require(packet.toBinaryData(padding: false)?.count == frameBytes)
        return packet
    }

    private func makePacket(
        type: MessageType,
        sender: PeerID = PeerID(str: "8877665544332211"),
        recipient: PeerID? = nil,
        ttl: UInt8 = TransportConfig.messageTTLDefault,
        payload: Data = Data([0x01, 0x02])
    ) -> BitchatPacket {
        BitchatPacket(
            type: type.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: recipient.flatMap { Data(hexString: $0.id) },
            timestamp: 1234,
            payload: payload,
            signature: nil,
            ttl: ttl
        )
    }
}
