@testable import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLEFragmentHandlerTests {
    private final class Recorder {
        /// Optional override for the assembly result; defaults to `.stored`.
        var appendResult: ((BLEFragmentHeader) -> BLEFragmentAssemblyBuffer.AppendResult)?
        var accepted = true

        var trackedPackets: [BitchatPacket] = []
        var appendedHeaders: [BLEFragmentHeader] = []
        var ingressChecks: [(packet: BitchatPacket, validationPeer: PeerID)] = []
        var reinjectedPackets: [(packet: BitchatPacket, from: PeerID)] = []
        var purgedStreamKeys: [BLEFragmentKey] = []
    }

    private let localPeerID = PeerID(str: "0102030405060708")
    private let remotePeerID = PeerID(str: "1122334455667788")

    private func makeHandler(recorder: Recorder) -> BLEFragmentHandler {
        let environment = BLEFragmentHandlerEnvironment(
            localPeerID: { [localPeerID] in localPeerID },
            trackPacketSeen: { packet in
                recorder.trackedPackets.append(packet)
            },
            appendFragment: { header in
                recorder.appendedHeaders.append(header)
                return recorder.appendResult?(header) ?? .stored(header: header, started: true)
            },
            isAcceptedIngressPayload: { packet, validationPeer, _ in
                recorder.ingressChecks.append((packet, validationPeer))
                return recorder.accepted
            },
            processReassembledPacket: { packet, from in
                recorder.reinjectedPackets.append((packet, from))
            },
            purgeCorruptedBroadcastStream: { key in
                recorder.purgedStreamKeys.append(key)
            }
        )
        return BLEFragmentHandler(environment: environment)
    }

    @Test
    func ownFragmentIsTrackedForSyncButNotAssembled() {
        let recorder = Recorder()
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(sender: localPeerID, index: 0, total: 2)

        handler.handle(packet, from: localPeerID)

        // Sync replay hands own fragments back after a relaunch; they must
        // re-enter the sync store (so the next round's filter covers them
        // and redelivery stops) without being reassembled.
        #expect(recorder.trackedPackets.count == 1)
        #expect(recorder.appendedHeaders.isEmpty)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    @Test
    func malformedFragmentPayloadIsIgnored() {
        let recorder = Recorder()
        let handler = makeHandler(recorder: recorder)
        let packet = BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: Data(hexString: remotePeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: 900_000,
            payload: Data([0x01, 0x02, 0x03]),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.trackedPackets.isEmpty)
        #expect(recorder.appendedHeaders.isEmpty)
    }

    @Test
    func broadcastFragmentIsTrackedAndAppended() {
        let recorder = Recorder()
        let handler = makeHandler(recorder: recorder)
        let chunk = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let packet = makeFragmentPacket(sender: remotePeerID, index: 0, total: 3, chunk: chunk)

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.trackedPackets.count == 1)
        #expect(recorder.appendedHeaders.count == 1)
        #expect(recorder.appendedHeaders.first?.index == 0)
        #expect(recorder.appendedHeaders.first?.total == 3)
        #expect(recorder.appendedHeaders.first?.originalType == MessageType.message.rawValue)
        #expect(recorder.appendedHeaders.first?.fragmentData == chunk)
        #expect(recorder.ingressChecks.isEmpty)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    @Test
    func directedFragmentIsNotTrackedForSync() {
        let recorder = Recorder()
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(
            sender: remotePeerID,
            index: 1,
            total: 3,
            recipientID: Data(hexString: localPeerID.id)
        )

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.trackedPackets.isEmpty)
        #expect(recorder.appendedHeaders.count == 1)
    }

    @Test
    func completedReassemblyReinjectsAcceptedPacketWithZeroTTL() throws {
        let innerSender = PeerID(str: "99AABBCCDDEEFF00")
        let innerPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: innerSender.id) ?? Data(),
            recipientID: nil,
            timestamp: 900_000,
            payload: Data("hello".utf8),
            signature: nil,
            ttl: 5
        )
        let reassembled = try #require(innerPacket.toBinaryData())

        let recorder = Recorder()
        recorder.appendResult = { header in
            .complete(header: header, reassembledData: reassembled, started: false)
        }
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(sender: remotePeerID, index: 1, total: 2)

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.ingressChecks.count == 1)
        #expect(recorder.ingressChecks.first?.validationPeer == innerSender)
        #expect(recorder.reinjectedPackets.count == 1)
        let reinjected = recorder.reinjectedPackets.first
        #expect(reinjected?.from == remotePeerID)
        #expect(reinjected?.packet.type == MessageType.message.rawValue)
        #expect(reinjected?.packet.payload == Data("hello".utf8))
        // Reassembled packets must re-enter the pipeline with TTL zeroed.
        #expect(reinjected?.packet.ttl == 0)
    }

    @Test
    func reassembledPacketForAnotherPeerIsLeftToItsFragments() throws {
        let thirdPeer = PeerID(str: "99AABBCCDDEEFF00")
        let innerPacket = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: remotePeerID.id) ?? Data(),
            recipientID: thirdPeer.routingData,
            timestamp: 900_000,
            payload: Data("ciphertext".utf8),
            signature: nil,
            ttl: 5
        )
        let reassembled = try #require(innerPacket.toBinaryData(padding: false))

        // In a broadcast train, or in one addressed to this node.
        for outerRecipient in [nil, localPeerID.routingData] as [Data?] {
            let recorder = Recorder()
            recorder.appendResult = { header in
                .complete(header: header, reassembledData: reassembled, started: false)
            }
            let handler = makeHandler(recorder: recorder)
            let fragment = makeFragmentPacket(
                sender: remotePeerID,
                index: 0,
                total: 1,
                originalType: MessageType.noiseEncrypted.rawValue,
                recipientID: outerRecipient
            )

            // The fragment keeps relaying; the inner packet stays out of the
            // receive path, where it would be marked as seen with no hops left.
            #expect(handler.handle(fragment, from: remotePeerID))
            #expect(recorder.reinjectedPackets.isEmpty)
        }
    }

    @Test
    func reassembledPacketForThisPeerIsReinjected() throws {
        let innerPacket = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: remotePeerID.id) ?? Data(),
            recipientID: localPeerID.routingData,
            timestamp: 900_000,
            payload: Data("ciphertext".utf8),
            signature: nil,
            ttl: 5
        )
        let reassembled = try #require(innerPacket.toBinaryData(padding: false))

        let recorder = Recorder()
        recorder.appendResult = { header in
            .complete(header: header, reassembledData: reassembled, started: false)
        }
        let handler = makeHandler(recorder: recorder)
        let fragment = makeFragmentPacket(
            sender: remotePeerID,
            index: 0,
            total: 1,
            originalType: MessageType.noiseEncrypted.rawValue,
            recipientID: localPeerID.routingData
        )

        #expect(handler.handle(fragment, from: remotePeerID))
        #expect(recorder.reinjectedPackets.count == 1)
    }

    @Test
    func rejectedReassembledPacketIsNotReinjected() throws {
        let innerPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: "99AABBCCDDEEFF00") ?? Data(),
            recipientID: nil,
            timestamp: 900_000,
            payload: Data("hello".utf8),
            signature: nil,
            ttl: 5
        )
        let reassembled = try #require(innerPacket.toBinaryData())

        let recorder = Recorder()
        recorder.accepted = false
        recorder.appendResult = { header in
            .complete(header: header, reassembledData: reassembled, started: false)
        }
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(sender: remotePeerID, index: 1, total: 2)

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.ingressChecks.count == 1)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    @Test
    func reassembledPacketPastItsTypeCapNeverReachesThePipeline() throws {
        // A large uncompressed inner frame streamed as compressed fragments
        // (each zero-filled chunk is a few dozen bytes on air) through the
        // real fragmenter and assembly buffer. One byte past the type's cap still fits the
        // assembly, whose ceiling adds framing, so decode must stop it.
        for type in [MessageType.message, .announce] {
            let cap = PacketPayloadLimits.maxPayloadBytes(forType: type.rawValue)
            var buffer = BLEFragmentAssemblyBuffer()
            let recorder = Recorder()
            recorder.appendResult = { header in
                buffer.append(header, maxInFlightAssemblies: 8)
            }
            let handler = makeHandler(recorder: recorder)

            for payloadSize in [cap, cap + 1] {
                let inner = BitchatPacket(
                    type: type.rawValue,
                    senderID: Data(hexString: "99AABBCCDDEEFF00") ?? Data(),
                    recipientID: nil,
                    timestamp: 900_000,
                    payload: uncompressiblePrefixThenZeros(count: payloadSize),
                    signature: nil,
                    ttl: 5,
                    version: payloadSize > Int(UInt16.max) ? 2 : 1
                )
                for fragment in try fragmentsAsReceived(inner) {
                    handler.handle(fragment, from: remotePeerID)
                }
            }

            #expect(
                recorder.reinjectedPackets.map(\.packet.payload.count) == [cap],
                "\(type.description) past its cap must not be reassembled into the pipeline"
            )
        }
    }

    @Test
    func reassembledPacketOfAnotherTypeThanItsFragmentsClaimIsDropped() throws {
        let innerPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: "99AABBCCDDEEFF00") ?? Data(),
            recipientID: nil,
            timestamp: 900_000,
            payload: Data("hello".utf8),
            signature: nil,
            ttl: 5
        )
        let reassembled = try #require(innerPacket.toBinaryData())

        let recorder = Recorder()
        recorder.appendResult = { header in
            .complete(header: header, reassembledData: reassembled, started: false)
        }
        let handler = makeHandler(recorder: recorder)
        // A file-transfer claim buys a framed-file-sized assembly; the
        // packet it produced must be a file transfer.
        let packet = makeFragmentPacket(
            sender: remotePeerID,
            index: 1,
            total: 2,
            originalType: MessageType.fileTransfer.rawValue
        )

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.ingressChecks.isEmpty)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    @Test
    func undecodableReassembledDataIsDropped() {
        let recorder = Recorder()
        recorder.appendResult = { header in
            .complete(header: header, reassembledData: Data([0x00, 0x01]), started: false)
        }
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(sender: remotePeerID, index: 1, total: 2)

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.ingressChecks.isEmpty)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    @Test
    func incompleteAssemblyDoesNotReinject() {
        let recorder = Recorder()
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(sender: remotePeerID, index: 0, total: 2)

        handler.handle(packet, from: remotePeerID)

        #expect(recorder.appendedHeaders.count == 1)
        #expect(recorder.ingressChecks.isEmpty)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    // A rejection by the assembly limits only what this node stores. The
    // fragment is still tracked for sync and still relayable, so an injected
    // fragment cannot block the honest stream for peers downstream.

    @Test
    func broadcastFragmentRejectedByTheAssemblyIsTrackedAndRelayable() {
        let rejections: [(BLEFragmentHeader) -> BLEFragmentAssemblyBuffer.AppendResult] = [
            { .mismatched(header: $0, expectedTotal: 2, expectedOriginalType: MessageType.message.rawValue) },
            { .oversized(header: $0, projectedSize: 2_000_000, limit: 1_000_000) }
        ]
        for rejection in rejections {
            let recorder = Recorder()
            recorder.appendResult = rejection
            let handler = makeHandler(recorder: recorder)
            let packet = makeFragmentPacket(sender: remotePeerID, index: 1, total: 3)

            #expect(handler.handle(packet, from: remotePeerID))
            #expect(recorder.trackedPackets.count == 1)
            #expect(recorder.reinjectedPackets.isEmpty)
        }
    }

    @Test
    func directedFragmentRejectedByTheAssemblyIsRelayable() {
        let recorder = Recorder()
        recorder.appendResult = {
            .mismatched(header: $0, expectedTotal: 2, expectedOriginalType: MessageType.message.rawValue)
        }
        let handler = makeHandler(recorder: recorder)
        let packet = makeFragmentPacket(
            sender: remotePeerID,
            index: 1,
            total: 3,
            recipientID: Data(hexString: "99AABBCCDDEEFF00")
        )

        #expect(handler.handle(packet, from: remotePeerID))
        #expect(recorder.trackedPackets.isEmpty)
    }

    @Test
    func honestFragmentsAfterAnInjectedFirstFragmentAreTrackedAndRelayable() {
        var buffer = BLEFragmentAssemblyBuffer()
        let recorder = Recorder()
        recorder.appendResult = { header in
            buffer.append(header, maxInFlightAssemblies: 8)
        }
        let handler = makeHandler(recorder: recorder)
        // The injected fragment arrives first and pins total 2 for the stream.
        let injected = makeFragmentPacket(sender: remotePeerID, index: 0, total: 2, chunk: Data([0xEE]))
        // The honest stream claims total 3, so the assembly rejects it here.
        let honest = [UInt16(1), 2].map {
            makeFragmentPacket(sender: remotePeerID, index: $0, total: 3, chunk: Data([UInt8($0)]))
        }

        #expect(handler.handle(injected, from: remotePeerID))
        for fragment in honest {
            #expect(handler.handle(fragment, from: remotePeerID))
        }
        #expect(recorder.trackedPackets.count == 3)
        #expect(recorder.reinjectedPackets.isEmpty)
    }

    @Test
    func relayedAndRSRFragmentedRequestSyncAreRejectedBeforeAssembly() {
        let relayedRecorder = Recorder()
        let relayedHandler = makeHandler(recorder: relayedRecorder)
        let relayed = makeFragmentPacket(
            sender: remotePeerID,
            index: 0,
            total: 2,
            originalType: MessageType.requestSync.rawValue,
            ttl: TransportConfig.messageTTLDefault
        )
        #expect(!relayedHandler.handle(relayed, from: remotePeerID))
        #expect(relayedRecorder.trackedPackets.isEmpty)
        #expect(relayedRecorder.appendedHeaders.isEmpty)
        #expect(relayedRecorder.ingressChecks.isEmpty)
        #expect(relayedRecorder.reinjectedPackets.isEmpty)

        let rsrRecorder = Recorder()
        let rsrHandler = makeHandler(recorder: rsrRecorder)
        var rsrFragment = makeFragmentPacket(
            sender: remotePeerID,
            index: 0,
            total: 2,
            originalType: MessageType.requestSync.rawValue,
            ttl: 0
        )
        rsrFragment.isRSR = true
        #expect(!rsrHandler.handle(rsrFragment, from: remotePeerID))
        #expect(rsrRecorder.trackedPackets.isEmpty)
        #expect(rsrRecorder.appendedHeaders.isEmpty)
        #expect(rsrRecorder.ingressChecks.isEmpty)
        #expect(rsrRecorder.reinjectedPackets.isEmpty)
    }

    @Test
    func linkLocalFragmentedRequestSyncReassemblesWithoutGossipTracking() throws {
        let filterIDs = (0..<20).map { i in
            Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, UInt8(i >> 8), UInt8(i & 0xFF)])
        }
        let filterString = try #require(RequestSyncPacket.encodeFragmentIdFilter(filterIDs))
        let syncRequest = RequestSyncPacket(
            p: 7,
            m: 128,
            data: Data((0..<128).map { UInt8($0 & 0xFF) }),
            types: .fragment,
            sinceTimestamp: 1_000_000,
            fragmentIdFilter: filterString
        )
        let syncPayload = syncRequest.encode()

        for recipient in [localPeerID.routingData, nil] {
            let inner = BitchatPacket(
                type: MessageType.requestSync.rawValue,
                senderID: remotePeerID.routingData ?? Data(),
                recipientID: recipient,
                timestamp: 900_000,
                payload: syncPayload,
                signature: nil,
                ttl: 0
            )
            let plan = try #require(BLEOutboundFragmentPlanner.makePlan(
                packet: inner,
                pad: false,
                maxChunk: 150,
                directedPeer: recipient != nil ? localPeerID : nil,
                defaultChunkSize: 150,
                bleMaxMTU: 185
            ))
            #expect(plan.fragmentPackets.count >= 2)

            for boundPeer in [remotePeerID, nil] as [PeerID?] {
                var buffer = BLEFragmentAssemblyBuffer()
                let recorder = Recorder()
                recorder.appendResult = { header in
                    buffer.append(header, maxInFlightAssemblies: 8)
                }
                let handler = makeHandler(recorder: recorder)

                for fragment in plan.fragmentPackets {
                    let wire = try #require(fragment.toBinaryData(padding: false))
                    let decoded = try #require(BinaryProtocol.decode(wire))
                    #expect(handler.handle(decoded, from: remotePeerID, boundPeerID: boundPeer))
                }

                #expect(recorder.trackedPackets.isEmpty)
                #expect(recorder.ingressChecks.count == 1)
                #expect(recorder.reinjectedPackets.count == 1)
                let reinjected = try #require(recorder.reinjectedPackets.first?.packet)
                #expect(reinjected.type == MessageType.requestSync.rawValue)
                #expect(reinjected.ttl == 0)
                #expect(RequestSyncPacket.decode(from: reinjected.payload)?.fragmentIdFilter == filterString)
            }
        }
    }

    @Test
    func reassembledRequestSyncRejectsNonzeroTTLForeignRecipientSpoofedInnerSenderAndRSR() throws {
        let thirdPeer = PeerID(str: "99AABBCCDDEEFF00")
        let syncPayload = RequestSyncPacket(p: 4, m: 16, data: Data([0x01, 0x02]), types: .publicMessages).encode()
        let invalidCases: [(sender: PeerID, recipient: PeerID?, ttl: UInt8, isRSR: Bool)] = [
            (remotePeerID, localPeerID, 1, false),
            (remotePeerID, thirdPeer, 0, false),
            (thirdPeer, localPeerID, 0, false),
            (remotePeerID, localPeerID, 0, true)
        ]

        for testCase in invalidCases {
            for boundPeer in [remotePeerID, nil] as [PeerID?] {
                let inner = BitchatPacket(
                    type: MessageType.requestSync.rawValue,
                    senderID: testCase.sender.routingData ?? Data(),
                    recipientID: testCase.recipient?.routingData,
                    timestamp: 900_000,
                    payload: syncPayload,
                    signature: nil,
                    ttl: testCase.ttl,
                    isRSR: testCase.isRSR
                )
                let reassembled = try #require(inner.toBinaryData(padding: false))

                let recorder = Recorder()
                recorder.appendResult = { header in
                    .complete(header: header, reassembledData: reassembled, started: false)
                }
                let handler = makeHandler(recorder: recorder)
                let fragment = makeFragmentPacket(
                    sender: remotePeerID,
                    index: 0,
                    total: 1,
                    originalType: MessageType.requestSync.rawValue,
                    recipientID: localPeerID.routingData,
                    ttl: 0
                )

                #expect(!handler.handle(fragment, from: remotePeerID, boundPeerID: boundPeer))
                #expect(recorder.ingressChecks.isEmpty)
                #expect(recorder.reinjectedPackets.isEmpty)
            }
        }
    }

    @Test
    func rsrFragmentReassemblyPropagatesRSRAndValidatesAgainstResponder() throws {
        let originalAuthor = PeerID(str: "99AABBCCDDEEFF00")
        let syncResponder = PeerID(str: "1122334455667788")
        // Third-party packet authored 10 minutes ago, well past the 2-minute
        // live timestamp skew window.
        let tenMinutesAgoMs = UInt64(Date().addingTimeInterval(-600).timeIntervalSince1970 * 1000)
        let inner = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(hexString: originalAuthor.id) ?? Data(),
            recipientID: nil,
            timestamp: tenMinutesAgoMs,
            payload: uncompressiblePrefixThenZeros(count: 1024),
            signature: nil,
            ttl: 5
        )
        let fragments = try fragmentsAsReceived(inner).map { fragment -> BitchatPacket in
            var copy = fragment
            copy.isRSR = true
            return copy
        }
        #expect(fragments.count >= 2)

        var buffer = BLEFragmentAssemblyBuffer()
        let recorder = Recorder()
        recorder.appendResult = { header in
            buffer.append(header, maxInFlightAssemblies: 8)
        }
        let handler = makeHandler(recorder: recorder)

        for fragment in fragments {
            handler.handle(fragment, from: originalAuthor, boundPeerID: syncResponder)
        }

        #expect(recorder.ingressChecks.count == 1)
        let rsrCheck = try #require(recorder.ingressChecks.first)
        #expect(rsrCheck.packet.isRSR == true)
        #expect(rsrCheck.validationPeer == syncResponder)
        #expect(recorder.reinjectedPackets.count == 1)
        let rsrReinjected = try #require(recorder.reinjectedPackets.first)
        #expect(rsrReinjected.packet.isRSR == true)
        #expect(rsrReinjected.from == syncResponder)
    }

    @Test
    func mixedRSRAndLiveFragmentsDoNotPromoteAssemblyToRSR() throws {
        let originalAuthor = PeerID(str: "99AABBCCDDEEFF00")
        let syncResponder = PeerID(str: "1122334455667788")
        let inner = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(hexString: originalAuthor.id) ?? Data(),
            recipientID: nil,
            timestamp: 900_000,
            payload: uncompressiblePrefixThenZeros(count: 1024),
            signature: nil,
            ttl: 5
        )
        var fragments = try fragmentsAsReceived(inner)
        #expect(fragments.count >= 2)
        // Only the first fragment arrived via RSR; later fragments were live.
        // Without outer RSR on every chunk, the assembly must not borrow the
        // RSR flag or responder from chunk 0.
        fragments[0].isRSR = true

        var buffer = BLEFragmentAssemblyBuffer()
        let recorder = Recorder()
        recorder.appendResult = { header in
            buffer.append(header, maxInFlightAssemblies: 8)
        }
        let handler = makeHandler(recorder: recorder)

        for (idx, fragment) in fragments.enumerated() {
            let boundPeer = idx == 0 ? syncResponder : originalAuthor
            handler.handle(fragment, from: originalAuthor, boundPeerID: boundPeer)
        }

        #expect(recorder.ingressChecks.count == 1)
        let mixedCheck = try #require(recorder.ingressChecks.first)
        #expect(mixedCheck.packet.isRSR == false)
        #expect(mixedCheck.validationPeer == originalAuthor)
        #expect(recorder.reinjectedPackets.count == 1)
    }

    @Test
    func cooperativeMultiPeerBoundRSRValidatesEveryContributingResponder() throws {
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let responderA = remotePeerID
        let responderB = PeerID(str: "8877665544332211")

        // When both contributing bound responders were asked, the split RSR train succeeds.
        let bothAskedRig = SyncReplyRig()
        bothAskedRig.requestSyncManager.registerRequest(to: responderA)
        bothAskedRig.requestSyncManager.registerRequest(to: responderB)
        let bothAskedHandler = makeHandler(rig: bothAskedRig)
        let reply = makeSyncReply(author: author, isRSR: false, timestamp: SyncReplyRig.nowMs - 3_600_000)
        let train = try fragments(of: reply, claimedSender: author, isRSR: true, servedTo: localPeerID)
        #expect(train.count >= 2)

        for (index, fragment) in train.enumerated() {
            let boundPeer = index == 0 ? responderA : responderB
            _ = ingest([fragment], boundPeerID: boundPeer, rig: bothAskedRig, handler: bothAskedHandler)
        }
        #expect(bothAskedRig.ingressChecks.map(\.peer) == [responderA, responderB])
        #expect(bothAskedRig.ingressChecks.map(\.accepted) == [true, true])
        #expect(bothAskedRig.reinjectedPackets.count == 1)

        // Even if called directly without outer ingress filtering, an unasked
        // second bound responder fails reassembly validation.
        let onlyOneAskedRig = SyncReplyRig()
        onlyOneAskedRig.requestSyncManager.registerRequest(to: responderA)
        let onlyOneAskedHandler = makeHandler(rig: onlyOneAskedRig)
        for (index, fragment) in train.enumerated() {
            let boundPeer = index == 0 ? responderA : responderB
            onlyOneAskedHandler.handle(fragment, from: author, boundPeerID: boundPeer)
        }
        #expect(onlyOneAskedRig.ingressChecks.map(\.peer) == [responderA, responderB])
        #expect(onlyOneAskedRig.ingressChecks.map(\.accepted) == [true, false])
        #expect(onlyOneAskedRig.reinjectedPackets.isEmpty)
    }

    @Test
    func cooperativeMultiPeerBoundRSRAcceptsEarlyResponderAfterIdleWindowExpires() throws {
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let responderA = remotePeerID
        let responderB = PeerID(str: "8877665544332211")

        let reply = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(hexString: author.id) ?? Data(),
            recipientID: nil,
            timestamp: SyncReplyRig.nowMs - 3_600_000,
            payload: Self.incompressiblePayload(count: 2_000),
            signature: nil,
            ttl: 0,
            isRSR: false
        )
        let train = try fragments(of: reply, claimedSender: author, isRSR: true, servedTo: localPeerID)
        try #require(train.count >= 4)

        // 1. Both responders are asked at t = 0; responderA delivers chunk 0 at t = 5s and leaves
        // range while responderB streams the remaining chunks through t = 60s (even after cleanup
        // evicts responderA's idle 30s entry at t = 40s).
        let rig = SyncReplyRig()
        rig.requestSyncManager.registerRequest(to: responderA)
        rig.requestSyncManager.registerRequest(to: responderB)
        let handler = makeHandler(rig: rig)

        rig.currentNowMs = SyncReplyRig.nowMs + 5_000
        #expect(ingest([train[0]], boundPeerID: responderA, rig: rig, handler: handler) == 1)

        rig.currentNowMs = SyncReplyRig.nowMs + 25_000
        #expect(ingest([train[1]], boundPeerID: responderB, rig: rig, handler: handler) == 1)

        rig.currentNowMs = SyncReplyRig.nowMs + 40_000
        rig.requestSyncManager.cleanup()
        #expect(!rig.isValidSyncResponse(responderA))

        rig.currentNowMs = SyncReplyRig.nowMs + 45_000
        #expect(ingest([train[2]], boundPeerID: responderB, rig: rig, handler: handler) == 1)

        rig.currentNowMs = SyncReplyRig.nowMs + 60_000
        let tail = Array(train.dropFirst(3))
        #expect(ingest(tail, boundPeerID: responderB, rig: rig, handler: handler) == tail.count)

        #expect(rig.ingressChecks.map(\.peer) == [responderA, responderB])
        #expect(rig.ingressChecks.map(\.accepted) == [true, true])
        #expect(rig.reinjectedPackets.count == 1)
        #expect(rig.reinjectedPackets.first?.packet.isRSR == true)

        // 2. If responderA's window had already expired when its chunk arrived directly at the
        // handler, it must not be treated as prevalidated.
        let expiredArrivalRig = SyncReplyRig()
        expiredArrivalRig.requestSyncManager.registerRequest(to: responderA)
        expiredArrivalRig.currentNowMs = SyncReplyRig.nowMs + 35_000
        expiredArrivalRig.requestSyncManager.registerRequest(to: responderB)
        let expiredArrivalHandler = makeHandler(rig: expiredArrivalRig)
        expiredArrivalHandler.handle(train[0], from: author, boundPeerID: responderA)
        #expect(ingest(Array(train.dropFirst()), boundPeerID: responderB, rig: expiredArrivalRig, handler: expiredArrivalHandler) == train.count - 1)
        #expect(expiredArrivalRig.reinjectedPackets.isEmpty)

        // 3. Early-responder prevalidation remains bounded by the 5-minute sync lifetime ceiling.
        let pastCeilingRig = SyncReplyRig()
        pastCeilingRig.requestSyncManager.registerRequest(to: responderA)
        pastCeilingRig.requestSyncManager.registerRequest(to: responderB)
        let pastCeilingHandler = makeHandler(rig: pastCeilingRig)

        pastCeilingRig.currentNowMs = SyncReplyRig.nowMs + 5_000
        #expect(ingest([train[0]], boundPeerID: responderA, rig: pastCeilingRig, handler: pastCeilingHandler) == 1)
        // responderB is re-requested at t = 295s and finishes at t = 310s (> 300s after responderA's chunk).
        pastCeilingRig.currentNowMs = SyncReplyRig.nowMs + 295_000
        pastCeilingRig.requestSyncManager.registerRequest(to: responderB)
        #expect(ingest([train[1]], boundPeerID: responderB, rig: pastCeilingRig, handler: pastCeilingHandler) == 1)
        pastCeilingRig.currentNowMs = SyncReplyRig.nowMs + 310_000
        #expect(ingest(Array(train.dropFirst(2)), boundPeerID: responderB, rig: pastCeilingRig, handler: pastCeilingHandler) == train.count - 2)
        #expect(pastCeilingRig.reinjectedPackets.isEmpty)
    }

    // MARK: Unbound-link RSR hardening

    @Test
    func unboundLinkRSRFragmentsDoNotUseClaimedSenderAsValidationPeer() throws {
        // The local peer asked servingPeer for sync, not author. On an unbound
        // link, crafted RSR fragments naming servingPeer pass outer ingress but
        // must be judged on the inner author on reassembly, never the claimed
        // sender.
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let servingPeer = remotePeerID

        for innerIsRSR in [false, true] {
            let rig = SyncReplyRig()
            rig.requestSyncManager.registerRequest(to: servingPeer)
            let handler = makeHandler(rig: rig)
            let reply = makeSyncReply(author: author, isRSR: innerIsRSR, timestamp: SyncReplyRig.nowMs - 3_600_000)
            let crafted = try fragments(of: reply, claimedSender: servingPeer, isRSR: true, servedTo: localPeerID)

            let admitted = ingest(crafted, boundPeerID: nil, rig: rig, handler: handler)

            #expect(admitted == crafted.count)
            #expect(rig.ingressChecks.count == 1)
            #expect(rig.ingressChecks.first?.packet.isRSR == true)
            #expect(rig.ingressChecks.first?.peer == author)
            #expect(rig.ingressChecks.first?.accepted == false)
            #expect(rig.reinjectedPackets.isEmpty)
        }
    }

    @Test
    func unboundRSRFragmentFollowedByBoundLiveFragmentDoesNotBorrowBoundPeer() throws {
        // Fragment 0 arrives flagged isRSR on an unbound link (no bound peer),
        // then the completing live (unflagged, fresh outer timestamp) fragments
        // arrive on servingPeer's bound link. Neither innerIsRSR == false nor
        // innerIsRSR == true may borrow servingPeer.
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let servingPeer = remotePeerID

        for innerIsRSR in [false, true] {
            let rig = SyncReplyRig()
            rig.requestSyncManager.registerRequest(to: servingPeer)
            let handler = makeHandler(rig: rig)
            let inner = makeSyncReply(author: author, isRSR: innerIsRSR, timestamp: SyncReplyRig.nowMs - 3_600_000)
            var train = try fragments(
                of: inner,
                claimedSender: servingPeer,
                isRSR: false,
                outerTimestamp: SyncReplyRig.nowMs - 1_000,
                servedTo: localPeerID
            )
            #expect(train.count >= 2)
            train[0].isRSR = true

            var admitted = 0
            for (index, fragment) in train.enumerated() {
                admitted += ingest([fragment], boundPeerID: index == 0 ? nil : servingPeer, rig: rig, handler: handler)
            }

            #expect(admitted == train.count)
            if innerIsRSR {
                #expect(rig.ingressChecks.isEmpty)
            } else {
                #expect(rig.ingressChecks.count == 1)
                #expect(rig.ingressChecks.first?.packet.isRSR == false)
                #expect(rig.ingressChecks.first?.peer == author)
                #expect(rig.ingressChecks.first?.accepted == false)
            }
            #expect(rig.reinjectedPackets.isEmpty)
        }
    }

    @Test
    func boundLiveFragmentFollowedByUnboundRSRFragmentDoesNotBorrowBoundPeer() throws {
        // Reverse mixed-train order: earlier fragments arrive live (unflagged,
        // fresh outer timestamp) on servingPeer's bound link, then the completing
        // fragment arrives flagged isRSR on an unbound link claiming servingPeer.
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let servingPeer = remotePeerID

        for innerIsRSR in [false, true] {
            let rig = SyncReplyRig()
            rig.requestSyncManager.registerRequest(to: servingPeer)
            let handler = makeHandler(rig: rig)
            let inner = makeSyncReply(author: author, isRSR: innerIsRSR, timestamp: SyncReplyRig.nowMs - 3_600_000)
            var train = try fragments(
                of: inner,
                claimedSender: servingPeer,
                isRSR: false,
                outerTimestamp: SyncReplyRig.nowMs - 1_000,
                servedTo: localPeerID
            )
            #expect(train.count >= 2)
            let lastIndex = train.count - 1
            train[lastIndex].isRSR = true

            var admitted = 0
            for (index, fragment) in train.enumerated() {
                admitted += ingest([fragment], boundPeerID: index < lastIndex ? servingPeer : nil, rig: rig, handler: handler)
            }

            #expect(admitted == train.count)
            if innerIsRSR {
                #expect(rig.ingressChecks.isEmpty)
            } else {
                #expect(rig.ingressChecks.count == 1)
                #expect(rig.ingressChecks.first?.packet.isRSR == false)
                #expect(rig.ingressChecks.first?.peer == author)
                #expect(rig.ingressChecks.first?.accepted == false)
            }
            #expect(rig.reinjectedPackets.isEmpty)
        }
    }

    @Test
    func liveFragmentsOnBoundLinkWrappingStaleInnerRSRPacketDoNotBorrowBoundPeer() throws {
        // Pure live-relay smuggling: every outer fragment arrives unflagged
        // (outer isRSR = false) with a fresh timestamp on servingPeer's bound
        // link, wrapping a stale third-party packet whose mutable inner isRSR
        // flag was flipped to true. Because servingPeer never sent an RSR
        // fragment, reassembly must drop the packet before payload validation.
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let servingPeer = remotePeerID
        let rig = SyncReplyRig()
        rig.requestSyncManager.registerRequest(to: servingPeer)
        let handler = makeHandler(rig: rig)
        let inner = makeSyncReply(author: author, isRSR: true, timestamp: SyncReplyRig.nowMs - 3_600_000)
        let train = try fragments(
            of: inner,
            claimedSender: author,
            isRSR: false,
            outerTimestamp: SyncReplyRig.nowMs - 1_000,
            servedTo: localPeerID
        )

        let admitted = ingest(train, boundPeerID: servingPeer, rig: rig, handler: handler)

        #expect(admitted == train.count)
        #expect(rig.ingressChecks.isEmpty)
        #expect(rig.reinjectedPackets.isEmpty)
    }

    @Test
    func broadcastSyncRequestStillAcceptsUnboundLinkRSRFragments() throws {
        // During discovery, GossipSyncManager registers a broadcast sync
        // request. Unbound-link hardening must still fall back to innerSender
        // (distinct from the outer claimedSender) and accept during the open
        // broadcast window.
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let rig = SyncReplyRig()
        rig.requestSyncManager.registerBroadcastRequest()
        let handler = makeHandler(rig: rig)
        let reply = makeSyncReply(author: author, isRSR: false, timestamp: SyncReplyRig.nowMs - 3_600_000)
        let train = try fragments(of: reply, claimedSender: remotePeerID, isRSR: true, servedTo: localPeerID)

        let admitted = ingest(train, boundPeerID: nil, rig: rig, handler: handler)

        #expect(admitted == train.count)
        #expect(rig.ingressChecks.count == 1)
        #expect(rig.ingressChecks.first?.peer == author)
        #expect(rig.ingressChecks.first?.accepted == true)
        #expect(rig.reinjectedPackets.count == 1)
        #expect(rig.reinjectedPackets.first?.packet.isRSR == true)
    }

    @Test
    func reassemblyFollowsDirectPathAcceptanceRuleAcrossBoundAndUnboundLinks() throws {
        // Across all 384 unique combinations of author (including localPeerID),
        // inner/outer RSR flags, age, request state, link binding, and outer
        // claimedSender:
        // - Reassembly never accepts a packet that single-frame ingress refuses.
        // - Whenever all fragments are admitted, reassembly matches single-frame
        //   ingress acceptance unless inner-only RSR without outer RSR fails
        //   closed early (or non-RSR self-loopback drops before ingress payload
        //   validation, matching single-frame `packetContext` self-loopback).
        let servingPeer = remotePeerID
        let otherAuthor = PeerID(str: "99AABBCCDDEEFF00")
        let requestStates: [[PeerID]] = [[], [servingPeer], [otherAuthor], [servingPeer, otherAuthor]]
        var comparisons = 0
        var fullyAdmitted = 0

        for author in [otherAuthor, servingPeer, localPeerID] {
            for innerFlagged in [false, true] {
                for outerFlagged in [false, true] {
                    for timestamp in [SyncReplyRig.nowMs - 1_000, SyncReplyRig.nowMs - 3_600_000] {
                        for requested in requestStates {
                            for boundPeer in [servingPeer, nil] as [PeerID?] {
                                for claimedSender in [otherAuthor, servingPeer] {
                                    let rig = SyncReplyRig()
                                    for peer in requested {
                                        rig.requestSyncManager.registerRequest(to: peer)
                                    }
                                    let handler = makeHandler(rig: rig)
                                    let reply = makeSyncReply(author: author, isRSR: innerFlagged, timestamp: timestamp)
                                    let train = try fragments(
                                        of: reply,
                                        claimedSender: claimedSender,
                                        isRSR: outerFlagged,
                                        servedTo: localPeerID
                                    )

                                    var effectiveReply = reply
                                    if outerFlagged {
                                        effectiveReply.isRSR = true
                                    }
                                    let directAccepted: Bool
                                    switch evaluate(effectiveReply, boundPeerID: boundPeer, rig: rig) {
                                    case .success: directAccepted = true
                                    case .failure: directAccepted = false
                                    }
                                    let admitted = ingest(train, boundPeerID: boundPeer, rig: rig, handler: handler)
                                    let reassemblyAccepted = !rig.reinjectedPackets.isEmpty

                                    let authorLabel = author == localPeerID ? "local" : (author == servingPeer ? "servingPeer" : "other")
                                    let label = "author=\(authorLabel) inner=\(innerFlagged) outer=\(outerFlagged) age=\(SyncReplyRig.nowMs - timestamp)ms requested=\(requested.map { $0 == servingPeer ? "servingPeer" : "other" }) bound=\(boundPeer == nil ? "none" : "servingPeer") claimed=\(claimedSender == servingPeer ? "servingPeer" : "other")"
                                    #expect(!reassemblyAccepted || directAccepted, "reassembly accepted a packet the direct path refuses: \(label)")
                                    if admitted == train.count {
                                        fullyAdmitted += 1
                                        let dropsBeforeIngressValidation = (innerFlagged && !outerFlagged)
                                            || (author == localPeerID && !outerFlagged)
                                        if !dropsBeforeIngressValidation {
                                            #expect(rig.ingressChecks.count == 1, "expected reassembly ingress check on fully admitted train: \(label)")
                                            #expect(reassemblyAccepted == directAccepted, "reassembly and direct path disagree on a fully admitted train: \(label)")
                                        } else {
                                            #expect(rig.ingressChecks.isEmpty, "early security gate should drop before ingress validation: \(label)")
                                            #expect(!reassemblyAccepted, "early security gate must drop: \(label)")
                                        }
                                    }
                                    comparisons += 1
                                }
                            }
                        }
                    }
                }
            }
        }

        #expect(comparisons == 384)
        #expect(fullyAdmitted == 192)
    }

    @Test
    func nestedFragmentsAreRejectedBeforeTrackingOrAssembly() {
        for boundPeer in [remotePeerID, nil] as [PeerID?] {
            for isRSR in [false, true] {
                for recipient in [nil, localPeerID.routingData] as [Data?] {
                    let recorder = Recorder()
                    let handler = makeHandler(recorder: recorder)
                    var nested = makeFragmentPacket(
                        sender: remotePeerID,
                        index: 0,
                        total: 1,
                        originalType: MessageType.fragment.rawValue,
                        recipientID: recipient,
                        ttl: 0
                    )
                    nested.isRSR = isRSR

                    #expect(!handler.handle(nested, from: remotePeerID, boundPeerID: boundPeer))
                    #expect(recorder.trackedPackets.isEmpty)
                    #expect(recorder.appendedHeaders.isEmpty)
                    #expect(recorder.ingressChecks.isEmpty)
                    #expect(recorder.reinjectedPackets.isEmpty)
                }
            }
        }
    }

    @Test
    func nonRSRSelfAuthoredInnerPacketWrappedInForeignOuterSenderIsDropped() throws {
        // An attacker wrapping our own recent signed packet inside non-RSR fragments
        // claiming a foreign outer sender bypasses outer self-loopback (`peerID == localPeerID`).
        // Reassembly must drop non-RSR self-authored inner payloads before zeroing `ttl = 0`
        // (and `BLEReceivePipeline.context` must require `isRSR` before disabling dedup).
        let selfPacket = makeSyncReply(author: localPeerID, isRSR: false, timestamp: SyncReplyRig.nowMs - 1_000)
        let nonRSRZeroTTL = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: localPeerID.routingData ?? Data(),
            recipientID: nil,
            timestamp: SyncReplyRig.nowMs - 1_000,
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: 0,
            isRSR: false
        )
        #expect(BLEReceivePipeline.context(for: nonRSRZeroTTL, localPeerID: localPeerID).shouldDeduplicate == true)

        var rsrZeroTTL = nonRSRZeroTTL
        rsrZeroTTL.isRSR = true
        #expect(BLEReceivePipeline.context(for: rsrZeroTTL, localPeerID: localPeerID).shouldDeduplicate == false)

        let rig = SyncReplyRig()
        let handler = makeHandler(rig: rig)
        let forgedTrain = try fragments(
            of: selfPacket,
            claimedSender: remotePeerID,
            isRSR: false,
            servedTo: nil
        )
        let admitted = ingest(forgedTrain, boundPeerID: nil, rig: rig, handler: handler)
        #expect(admitted == forgedTrain.count)
        #expect(rig.reinjectedPackets.isEmpty)

        // Positive control: a solicited bound-RSR sync restore of our own message still delivers.
        let rsrRig = SyncReplyRig()
        rsrRig.requestSyncManager.registerRequest(to: remotePeerID)
        let rsrHandler = makeHandler(rig: rsrRig)
        let rsrTrain = try fragments(
            of: selfPacket,
            claimedSender: remotePeerID,
            isRSR: true,
            servedTo: localPeerID
        )
        let rsrAdmitted = ingest(rsrTrain, boundPeerID: remotePeerID, rig: rsrRig, handler: rsrHandler)
        #expect(rsrAdmitted == rsrTrain.count)
        #expect(rsrRig.reinjectedPackets.count == 1)
        #expect(rsrRig.reinjectedPackets.first?.packet.isRSR == true)
    }

    @Test
    func foreignDirectedOuterFragmentsSkipLocalAssemblyWhileRemainingRelayable() {
        let thirdPeer = PeerID(str: "99AABBCCDDEEFF00")
        let recorder = Recorder()
        let handler = makeHandler(recorder: recorder)
        let foreignDirected = makeFragmentPacket(
            sender: remotePeerID,
            index: 0,
            total: 2,
            originalType: MessageType.noiseEncrypted.rawValue,
            recipientID: thirdPeer.routingData
        )

        #expect(handler.handle(foreignDirected, from: remotePeerID))
        #expect(recorder.trackedPackets.isEmpty)
        #expect(recorder.appendedHeaders.isEmpty)
        #expect(recorder.reinjectedPackets.isEmpty)

        // Foreign-directed REQUEST_SYNC fragments remain strictly link-local and are dropped (not relayed).
        let foreignSync = makeFragmentPacket(
            sender: remotePeerID,
            index: 0,
            total: 2,
            originalType: MessageType.requestSync.rawValue,
            recipientID: thirdPeer.routingData,
            ttl: 0
        )
        #expect(!handler.handle(foreignSync, from: remotePeerID))
        #expect(recorder.appendedHeaders.isEmpty)
    }

    @Test
    func corruptedCompletedBroadcastStreamPurgesCachedFragmentsFromGossip() throws {
        // 1. Decode failure, inner-RSR smuggling, and originalType mismatch on a broadcast
        //    stream must purge `(sender, id)` so poisoned chunks do not blackhole GCS resync
        //    or get re-served to peers; directed failures do not touch broadcast gossip.
        let innerMessage = makeSyncReply(author: remotePeerID, isRSR: false, timestamp: SyncReplyRig.nowMs)
        let validBytes = try #require(innerMessage.toBinaryData(padding: false))
        let innerRSRBytes = try #require(makeSyncReply(author: remotePeerID, isRSR: true, timestamp: SyncReplyRig.nowMs).toBinaryData(padding: false))

        let cases: [(bytes: Data, claimedType: UInt8, isBroadcast: Bool, expectsPurge: Bool)] = [
            (Data([0xFF, 0x00, 0xAA]), MessageType.message.rawValue, true, true),
            (innerRSRBytes, MessageType.message.rawValue, true, true),
            (validBytes, MessageType.fileTransfer.rawValue, true, true),
            (Data([0xFF, 0x00, 0xAA]), MessageType.noiseEncrypted.rawValue, false, false)
        ]

        for (caseIndex, testCase) in cases.enumerated() {
            let recorder = Recorder()
            recorder.appendResult = { header in
                .complete(header: header, reassembledData: testCase.bytes, started: false)
            }
            let handler = makeHandler(recorder: recorder)
            let packet = makeFragmentPacket(
                sender: remotePeerID,
                index: 0,
                total: 2,
                originalType: testCase.claimedType,
                recipientID: testCase.isBroadcast ? nil : localPeerID.routingData
            )
            let expectedKey = try #require(BLEFragmentHeader.fragmentKey(for: packet))

            #expect(!handler.handle(packet, from: remotePeerID), "case \(caseIndex)")
            if testCase.expectsPurge {
                #expect(recorder.purgedStreamKeys == [expectedKey], "case \(caseIndex)")
            } else {
                #expect(recorder.purgedStreamKeys.isEmpty, "case \(caseIndex)")
            }
        }

        // 2. GossipSyncManager.removeFragments(forKey:) purges only the poisoned `(sender, id)`
        //    stream and never deletes another sender's fragments sharing the same 64-bit stream ID.
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.boardSyncIntervalSeconds = 0
        let manager = GossipSyncManager(
            myPeerID: localPeerID,
            config: config,
            requestSyncManager: RequestSyncManager()
        )
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let otherPeerID = PeerID(str: "99AABBCCDDEEFF00")
        func makeGossipFragment(sender: PeerID = remotePeerID, streamByte: UInt8) -> BitchatPacket {
            var payload = Data(repeating: streamByte, count: 8)
            payload.append(contentsOf: [0, 0, 0, 2, MessageType.message.rawValue, 0xAA, 0xBB])
            return BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: sender.routingData ?? Data(),
                recipientID: nil,
                timestamp: nowMs,
                payload: payload,
                signature: nil,
                ttl: 3
            )
        }
        let poisoned = makeGossipFragment(sender: remotePeerID, streamByte: 0x41)
        let healthySameSender = makeGossipFragment(sender: remotePeerID, streamByte: 0x42)
        let healthyOtherSenderSameStreamID = makeGossipFragment(sender: otherPeerID, streamByte: 0x41)
        manager.onPublicPacketSeen(poisoned)
        manager.onPublicPacketSeen(healthySameSender)
        manager.onPublicPacketSeen(healthyOtherSenderSameStreamID)
        manager._performMaintenanceSynchronously(now: Date())

        let poisonedKey = try #require(BLEFragmentHeader.fragmentKey(for: poisoned))
        manager.removeFragments(forKey: poisonedKey)
        manager._performMaintenanceSynchronously(now: Date())

        final class BoxDelegate: GossipSyncManager.Delegate {
            var served: [BitchatPacket] = []
            func sendPacket(_ packet: BitchatPacket) {}
            func sendPacket(to peerID: PeerID, packet: BitchatPacket) { served.append(packet) }
            func signPacketForBroadcast(_ packet: BitchatPacket) -> BitchatPacket { packet }
            func getConnectedPeers() -> [PeerID] { [] }
        }
        let delegate = BoxDelegate()
        manager.delegate = delegate
        manager.handleRequestSync(
            from: PeerID(str: "AAAAAAAAAAAAAAAA"),
            request: RequestSyncPacket(p: 4, m: 1, data: Data(), types: [.fragment])
        )
        manager._performMaintenanceSynchronously(now: Date())

        let servedKeys = Set(delegate.served.compactMap { BLEFragmentHeader.fragmentKey(for: $0) })
        let expectedKeys = Set([
            try #require(BLEFragmentHeader.fragmentKey(for: healthySameSender)),
            try #require(BLEFragmentHeader.fragmentKey(for: healthyOtherSenderSameStreamID))
        ])
        #expect(servedKeys == expectedKeys)
    }

    @Test
    func stalledBroadcastRecoveryPastLiveSkewWindowValidatesAgainstAssemblyStart() throws {
        let author = PeerID(str: "99AABBCCDDEEFF00")
        let servingPeer = remotePeerID

        // 1. Live broadcast chunks 0..<(N-1) arrive while inner timestamp is fresh (-60 s),
        //    then the final chunk arrives via targeted `fragmentIdFilter` RSR 150 s later
        //    (total age 210 s > 120 s live skew, assembly duration 150 s <= 300 s cap).
        //    Because live chunks remain non-RSR (`completedHeader.isRSR == false`), validation
        //    must check past-skew against `assemblyStartedAt` without mutating `packet.timestamp`.
        do {
            let rig = SyncReplyRig()
            let handler = makeHandler(rig: rig)
            let originalTimestamp = SyncReplyRig.nowMs - 60_000
            let inner = makeSyncReply(author: author, isRSR: false, timestamp: originalTimestamp)
            let liveTrain = try fragments(
                of: inner,
                claimedSender: author,
                isRSR: false,
                outerTimestamp: SyncReplyRig.nowMs - 1_000,
                servedTo: nil
            )
            #expect(liveTrain.count >= 2)
            let livePrefix = Array(liveTrain.dropLast())
            #expect(ingest(livePrefix, boundPeerID: nil, rig: rig, handler: handler) == livePrefix.count)

            rig.currentNowMs = SyncReplyRig.nowMs + 150_000
            rig.requestSyncManager.registerRequest(to: servingPeer)
            var recoveredTail = try #require(liveTrain.last)
            recoveredTail.isRSR = true
            recoveredTail.ttl = 0
            #expect(ingest([recoveredTail], boundPeerID: servingPeer, rig: rig, handler: handler) == 1)

            let reinjected = try #require(rig.reinjectedPackets.first)
            #expect(reinjected.packet.isRSR == false)
            #expect(reinjected.packet.timestamp == originalTimestamp)
        }

        // 2. An inner packet that was already > 120 s stale when chunk 0 arrived is still rejected.
        do {
            let rig = SyncReplyRig()
            let handler = makeHandler(rig: rig)
            let alreadyStaleInner = makeSyncReply(author: author, isRSR: false, timestamp: SyncReplyRig.nowMs - 180_000)
            let train = try fragments(
                of: alreadyStaleInner,
                claimedSender: author,
                isRSR: false,
                outerTimestamp: SyncReplyRig.nowMs - 1_000,
                servedTo: nil
            )
            #expect(ingest(Array(train.dropLast()), boundPeerID: nil, rig: rig, handler: handler) == train.count - 1)
            rig.currentNowMs = SyncReplyRig.nowMs + 10_000
            rig.requestSyncManager.registerRequest(to: servingPeer)
            var tail = try #require(train.last)
            tail.isRSR = true
            tail.ttl = 0
            #expect(ingest([tail], boundPeerID: servingPeer, rig: rig, handler: handler) == 1)
            #expect(rig.reinjectedPackets.isEmpty)
        }

        // 3. Assembly-duration credit is bounded by `maxReassemblyDurationAllowanceMs` (300 s),
        //    and future-dated inner timestamps (`> nowMs + 120 s`) remain rejected.
        do {
            let rig = SyncReplyRig()
            let handler = makeHandler(rig: rig)
            let inner = makeSyncReply(author: author, isRSR: false, timestamp: SyncReplyRig.nowMs)
            let train = try fragments(
                of: inner,
                claimedSender: author,
                isRSR: false,
                outerTimestamp: SyncReplyRig.nowMs,
                servedTo: nil
            )
            #expect(ingest(Array(train.dropLast()), boundPeerID: nil, rig: rig, handler: handler) == train.count - 1)
            rig.currentNowMs = SyncReplyRig.nowMs + 450_000
            rig.requestSyncManager.registerRequest(to: servingPeer)
            var tail = try #require(train.last)
            tail.isRSR = true
            tail.ttl = 0
            #expect(ingest([tail], boundPeerID: servingPeer, rig: rig, handler: handler) == 1)
            #expect(rig.reinjectedPackets.isEmpty)
        }

        do {
            let rig = SyncReplyRig()
            let handler = makeHandler(rig: rig)
            let futureInner = makeSyncReply(author: author, isRSR: false, timestamp: SyncReplyRig.nowMs + 200_000)
            let train = try fragments(
                of: futureInner,
                claimedSender: author,
                isRSR: false,
                outerTimestamp: SyncReplyRig.nowMs,
                servedTo: nil
            )
            #expect(ingest(train, boundPeerID: nil, rig: rig, handler: handler) == train.count)
            #expect(rig.reinjectedPackets.isEmpty)
        }
    }

    /// Every byte value once, then zeros: the encoder leaves the inner
    /// payload uncompressed (100% byte diversity), while the zero chunks
    /// compress inside their fragments.
    private func uncompressiblePrefixThenZeros(count: Int) -> Data {
        var payload = Data((0...255).map { UInt8($0) })
        payload.append(Data(count: count - payload.count))
        return payload
    }

    /// Fragments `packet` with the real planner, then puts each fragment
    /// through the wire codec as a receiver would.
    private func fragmentsAsReceived(_ packet: BitchatPacket) throws -> [BitchatPacket] {
        let request = BLEOutboundFragmentTransferRequest(
            packet: packet,
            pad: false,
            maxChunk: nil,
            directedPeer: nil,
            transferId: nil
        )
        let plan = try #require(BLEOutboundFragmentPlanner.makePlan(
            for: request,
            defaultChunkSize: TransportConfig.bleDefaultFragmentSize,
            bleMaxMTU: 512
        ))
        var compressedFragments = 0
        let received = try plan.fragmentPackets.map { fragment in
            let frame = try #require(fragment.toBinaryData())
            if frame[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed != 0 {
                compressedFragments += 1
            }
            return try #require(BinaryProtocol.decode(frame))
        }
        // All but the first (the diverse bytes) and a short tail.
        #expect(compressedFragments >= received.count - 2)
        return received
    }

    private func makeFragmentPacket(
        sender: PeerID,
        index: UInt16,
        total: UInt16,
        originalType: UInt8 = MessageType.message.rawValue,
        chunk: Data = Data([0xAA, 0xBB]),
        recipientID: Data? = nil,
        ttl: UInt8 = TransportConfig.messageTTLDefault
    ) -> BitchatPacket {
        var payload = Data()
        payload.append(contentsOf: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77]) // fragment ID
        payload.append(UInt8(index >> 8))
        payload.append(UInt8(index & 0xFF))
        payload.append(UInt8(total >> 8))
        payload.append(UInt8(total & 0xFF))
        payload.append(originalType)
        payload.append(chunk)

        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: recipientID,
            timestamp: 900_000,
            payload: payload,
            signature: nil,
            ttl: ttl
        )
    }

    // MARK: Sync reply rig

    private final class SyncReplyRig {
        static let nowMs: UInt64 = 1_800_000_000_000
        var currentNowMs: UInt64 = SyncReplyRig.nowMs
        var currentNow: Date { Date(timeIntervalSince1970: TimeInterval(currentNowMs) / 1000) }

        lazy var requestSyncManager = RequestSyncManager(now: { [unowned self] in
            TimeInterval(self.currentNowMs) / 1000
        })
        var buffer = BLEFragmentAssemblyBuffer()
        var ingressChecks: [(packet: BitchatPacket, peer: PeerID, accepted: Bool)] = []
        var reinjectedPackets: [(packet: BitchatPacket, from: PeerID)] = []

        func isValidSyncResponse(_ peerID: PeerID) -> Bool {
            requestSyncManager.isValidResponse(from: peerID, isRSR: true)
        }
    }

    private func makeHandler(rig: SyncReplyRig) -> BLEFragmentHandler {
        let environment = BLEFragmentHandlerEnvironment(
            localPeerID: { [localPeerID] in localPeerID },
            trackPacketSeen: { _ in },
            appendFragment: { header in
                rig.buffer.append(
                    header,
                    maxInFlightAssemblies: TransportConfig.bleMaxInFlightAssemblies,
                    now: rig.currentNow
                )
            },
            isAcceptedIngressPayload: { packet, peer, assemblyStartedAt in
                let validationNowMs = BLEFragmentHandler.effectiveValidationNowMs(
                    for: packet,
                    assemblyStartedAt: assemblyStartedAt,
                    nowMs: rig.currentNowMs
                )
                let result = BLEIngressPacketGuard.validatePayload(
                    packet,
                    from: peer,
                    nowMs: validationNowMs,
                    isValidSyncResponse: rig.isValidSyncResponse
                )
                let accepted: Bool
                switch result {
                case .success: accepted = true
                case .failure: accepted = false
                }
                rig.ingressChecks.append((packet, peer, accepted))
                return accepted
            },
            processReassembledPacket: { packet, from in
                rig.reinjectedPackets.append((packet, from))
            },
            now: { rig.currentNow },
            isValidSyncResponder: rig.isValidSyncResponse,
            isAcceptedPrevalidatedRSRPayload: { packet, peer in
                let result = BLEIngressPacketGuard.validatePayload(
                    packet,
                    from: peer,
                    nowMs: rig.currentNowMs,
                    isValidSyncResponse: { _ in true }
                )
                let accepted: Bool
                switch result {
                case .success: accepted = true
                case .failure: accepted = false
                }
                rig.ingressChecks.append((packet, peer, accepted))
                return accepted
            }
        )
        return BLEFragmentHandler(environment: environment)
    }

    private func makeSyncReply(author: PeerID, isRSR: Bool, timestamp: UInt64) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: author.routingData ?? Data(),
            recipientID: nil,
            timestamp: timestamp,
            payload: Self.incompressiblePayload(count: 1_200),
            signature: nil,
            ttl: 0,
            isRSR: isRSR
        )
    }

    private func fragments(
        of reply: BitchatPacket,
        claimedSender: PeerID? = nil,
        isRSR: Bool? = nil,
        outerTimestamp: UInt64? = nil,
        servedTo requester: PeerID?
    ) throws -> [BitchatPacket] {
        let request = BLEOutboundFragmentTransferRequest(
            packet: reply,
            pad: false,
            maxChunk: nil,
            directedPeer: requester,
            transferId: nil
        )
        let plan = try #require(BLEOutboundFragmentPlanner.makePlan(
            for: request,
            defaultChunkSize: TransportConfig.bleDefaultFragmentSize,
            bleMaxMTU: 512
        ))
        #expect(plan.totalFragments > 1)
        return plan.fragmentPackets.map { fragment in
            BitchatPacket(
                type: fragment.type,
                senderID: claimedSender?.routingData ?? fragment.senderID,
                recipientID: fragment.recipientID,
                timestamp: outerTimestamp ?? fragment.timestamp,
                payload: fragment.payload,
                signature: nil,
                ttl: fragment.ttl,
                version: fragment.version,
                route: fragment.route,
                isRSR: isRSR ?? fragment.isRSR
            )
        }
    }

    private static func incompressiblePayload(count: Int) -> Data {
        var state: UInt32 = 0x2545_F491
        return Data((0..<count).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
    }

    @discardableResult
    private func ingest(
        _ fragments: [BitchatPacket],
        boundPeerID: PeerID?,
        rig: SyncReplyRig,
        handler: BLEFragmentHandler
    ) -> Int {
        var admitted = 0
        for fragment in fragments {
            guard case .success = evaluate(fragment, boundPeerID: boundPeerID, rig: rig) else { continue }
            admitted += 1
            handler.handle(
                fragment,
                from: PeerID(hexData: fragment.senderID),
                boundPeerID: boundPeerID
            )
        }
        return admitted
    }

    private func evaluate(
        _ packet: BitchatPacket,
        boundPeerID: PeerID?,
        rig: SyncReplyRig
    ) -> Result<BLEIngressPacketContext, BLEIngressPacketGuard.Rejection> {
        BLEIngressPacketGuard.evaluate(
            packet: packet,
            claimedSenderID: PeerID(hexData: packet.senderID),
            boundPeerID: boundPeerID,
            localPeerID: localPeerID,
            directAnnounceTTL: TransportConfig.messageTTLDefault,
            nowMs: rig.currentNowMs,
            isValidSyncResponse: rig.isValidSyncResponse
        )
    }
}
