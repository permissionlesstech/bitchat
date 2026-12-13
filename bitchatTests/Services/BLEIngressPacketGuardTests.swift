import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("BLE ingress packet guard tests")
struct BLEIngressPacketGuardTests {
    @Test("valid packets return the received and validation peer context")
    func validPacketsReturnContext() throws {
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let sender = PeerID(str: "8899aabbccddeeff")
        let packet = makePacket(sender: sender, timestamp: 1_000)

        let context = try #require(success(BLEIngressPacketGuard.evaluate(
            packet: packet,
            claimedSenderID: sender,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )))

        #expect(context.receivedFromPeerID == bound)
        #expect(context.validationPeerID == sender)
    }

    @Test("self loopback and request-sync spoofing are rejected before timestamp checks")
    func linkBindingRejectionsWinBeforeTimestampChecks() {
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let claimed = PeerID(str: "8899aabbccddeeff")
        let selfPacket = makePacket(sender: local, timestamp: 0)
        let spoofedRequestSync = makePacket(type: .requestSync, sender: claimed, timestamp: 0, ttl: 0)

        let selfResult = BLEIngressPacketGuard.evaluate(
            packet: selfPacket,
            claimedSenderID: local,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000_000,
            isValidSyncResponse: { _ in false }
        )
        let spoofResult = BLEIngressPacketGuard.evaluate(
            packet: spoofedRequestSync,
            claimedSenderID: claimed,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000_000,
            isValidSyncResponse: { _ in false }
        )

        #expect(selfResult == .failure(.selfLoopback(packetType: MessageType.message.rawValue)))
        #expect(spoofResult == .failure(.directSenderMismatch(boundPeerID: bound, claimedSenderID: claimed)))
    }

    @Test("direct announce with a mismatched binding flows through to normal validation")
    func directAnnounceMismatchStillValidatesTimestamp() throws {
        // Rotation heal path: the announce passes the binding check attributed
        // to the claimed sender, but stays subject to timestamp validation.
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let claimed = PeerID(str: "8899aabbccddeeff")
        let freshAnnounce = makePacket(type: .announce, sender: claimed, timestamp: 1_000_000, ttl: 7)
        let staleAnnounce = makePacket(type: .announce, sender: claimed, timestamp: 0, ttl: 7)

        let freshContext = try #require(success(BLEIngressPacketGuard.evaluate(
            packet: freshAnnounce,
            claimedSenderID: claimed,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000_000,
            isValidSyncResponse: { _ in false }
        )))
        let staleResult = BLEIngressPacketGuard.evaluate(
            packet: staleAnnounce,
            claimedSenderID: claimed,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000_000,
            isValidSyncResponse: { _ in false }
        )

        #expect(freshContext.receivedFromPeerID == claimed)
        #expect(freshContext.validationPeerID == claimed)
        #expect(staleResult == .failure(.timestampSkew(
            peerID: claimed,
            skewMs: 1_000_000,
            maxSkewMs: 120_000
        )))
    }

    @Test("timestamp skew outside the window is rejected")
    func timestampSkewIsRejected() {
        let local = PeerID(str: "0011223344556677")
        let sender = PeerID(str: "1122334455667788")
        let packet = makePacket(sender: sender, timestamp: 1_000)

        let result = BLEIngressPacketGuard.evaluate(
            packet: packet,
            claimedSenderID: sender,
            boundPeerID: nil,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 200_000,
            maxTimestampSkewMs: 120_000,
            isValidSyncResponse: { _ in false }
        )

        #expect(result == .failure(.timestampSkew(
            peerID: sender,
            skewMs: 199_000,
            maxSkewMs: 120_000
        )))
    }

    @Test("valid RSR packets use bound peer validation and bypass the past timestamp bound")
    func validRSRUsesBoundPeerAndBypassesTimestamp() throws {
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let sender = PeerID(str: "8899aabbccddeeff")
        var packet = makePacket(sender: sender, timestamp: 1, ttl: 0)
        packet.isRSR = true

        let context = try #require(success(BLEIngressPacketGuard.evaluate(
            packet: packet,
            claimedSenderID: sender,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000_000,
            isValidSyncResponse: { $0 == bound }
        )))

        #expect(context.receivedFromPeerID == bound)
        #expect(context.validationPeerID == bound)
    }

    @Test("valid RSR packets dated beyond the skew window are rejected")
    func futureDatedRSRIsRejected() throws {
        // Sync replies may replay old packets but never future-dated ones:
        // UInt64.max used to reach the UI (and trap) or pin the gossip store.
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let sender = PeerID(str: "8899aabbccddeeff")
        let nowMs: UInt64 = 1_000_000
        let skewMs: UInt64 = 120_000

        var syncWindowQueries = 0
        func evaluateRSR(timestamp: UInt64) -> Result<BLEIngressPacketContext, BLEIngressPacketGuard.Rejection> {
            var packet = makePacket(sender: sender, timestamp: timestamp, ttl: 0)
            packet.isRSR = true
            return BLEIngressPacketGuard.evaluate(
                packet: packet,
                claimedSenderID: sender,
                boundPeerID: bound,
                localPeerID: local,
                directAnnounceTTL: 7,
                nowMs: nowMs,
                maxTimestampSkewMs: skewMs,
                isValidSyncResponse: {
                    syncWindowQueries += 1
                    return $0 == bound
                }
            )
        }

        #expect(evaluateRSR(timestamp: .max) == .failure(.timestampSkew(
            peerID: bound,
            skewMs: .max - nowMs,
            maxSkewMs: skewMs
        )))
        #expect(evaluateRSR(timestamp: nowMs + skewMs + 1) == .failure(.timestampSkew(
            peerID: bound,
            skewMs: skewMs + 1,
            maxSkewMs: skewMs
        )))
        // Rejected future-dated RSR frames must not consult or slide RequestSyncManager.
        #expect(syncWindowQueries == 0)
        // The edge of the window is still tolerated clock skew.
        let edgeContext = try #require(success(evaluateRSR(timestamp: nowMs + skewMs)))
        #expect(edgeContext.validationPeerID == bound)

        // Reassembled inner packets are checked through validatePayload alone.
        var innerPacket = makePacket(sender: sender, timestamp: .max)
        innerPacket.isRSR = true
        let innerResult = BLEIngressPacketGuard.validatePayload(
            innerPacket,
            from: sender,
            nowMs: nowMs,
            maxTimestampSkewMs: skewMs,
            isValidSyncResponse: { _ in true }
        )
        guard case .failure(.timestampSkew) = innerResult else {
            Issue.record("Expected a future-dated reassembled RSR packet to be rejected, got \(innerResult)")
            return
        }
    }

    @Test("invalid RSR packets are rejected")
    func invalidRSRIsRejected() {
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let sender = PeerID(str: "8899aabbccddeeff")
        var packet = makePacket(sender: sender, timestamp: 1, ttl: 0)
        packet.isRSR = true

        let result = BLEIngressPacketGuard.evaluate(
            packet: packet,
            claimedSenderID: sender,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000_000,
            isValidSyncResponse: { _ in false }
        )

        #expect(result == .failure(.invalidRSR(peerID: bound)))
    }

    @Test("directed request-sync for another peer is rejected while local and broadcast are accepted")
    func foreignDirectedRequestSyncIsRejected() throws {
        let local = PeerID(str: "0011223344556677")
        let sender = PeerID(str: "1122334455667788")
        let other = PeerID(str: "8899aabbccddeeff")

        let foreignPacket = makePacket(
            type: .requestSync,
            sender: sender,
            recipient: other,
            timestamp: 1_000,
            ttl: 0
        )
        let localPacket = makePacket(
            type: .requestSync,
            sender: sender,
            recipient: local,
            timestamp: 1_000,
            ttl: 0
        )
        let broadcastPacket = makePacket(
            type: .requestSync,
            sender: sender,
            recipient: nil,
            timestamp: 1_000,
            ttl: 0
        )

        let foreignResult = BLEIngressPacketGuard.evaluate(
            packet: foreignPacket,
            claimedSenderID: sender,
            boundPeerID: sender,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )
        let localContext = try #require(success(BLEIngressPacketGuard.evaluate(
            packet: localPacket,
            claimedSenderID: sender,
            boundPeerID: sender,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )))
        let broadcastContext = try #require(success(BLEIngressPacketGuard.evaluate(
            packet: broadcastPacket,
            claimedSenderID: sender,
            boundPeerID: sender,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )))

        #expect(foreignResult == .failure(.foreignRequestSync(recipientID: other)))
        #expect(localContext.receivedFromPeerID == sender)
        #expect(broadcastContext.receivedFromPeerID == sender)
    }

    @Test("fragmented request-sync enforces foreign recipient and direct sender binding at ingress")
    func foreignAndMismatchedFragmentedRequestSyncAreRejected() throws {
        let local = PeerID(str: "0011223344556677")
        let sender = PeerID(str: "1122334455667788")
        let bound = PeerID(str: "2233445566778899")
        let other = PeerID(str: "8899aabbccddeeff")

        var fragmentPayload = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])
        fragmentPayload.append(contentsOf: [0x00, 0x00, 0x00, 0x02])
        fragmentPayload.append(MessageType.requestSync.rawValue)
        fragmentPayload.append(contentsOf: [0xAA, 0xBB])

        let foreignFragment = BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: sender.routingData ?? Data(),
            recipientID: other.routingData,
            timestamp: 1_000,
            payload: fragmentPayload,
            signature: nil,
            ttl: 0
        )
        let mismatchedFragment = BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: sender.routingData ?? Data(),
            recipientID: local.routingData,
            timestamp: 1_000,
            payload: fragmentPayload,
            signature: nil,
            ttl: 0
        )

        let foreignResult = BLEIngressPacketGuard.evaluate(
            packet: foreignFragment,
            claimedSenderID: sender,
            boundPeerID: sender,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )
        let mismatchResult = BLEIngressPacketGuard.evaluate(
            packet: mismatchedFragment,
            claimedSenderID: sender,
            boundPeerID: bound,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )
        let localContext = try #require(success(BLEIngressPacketGuard.evaluate(
            packet: mismatchedFragment,
            claimedSenderID: sender,
            boundPeerID: sender,
            localPeerID: local,
            directAnnounceTTL: 7,
            nowMs: 1_000,
            isValidSyncResponse: { _ in false }
        )))

        #expect(foreignResult == .failure(.foreignRequestSync(recipientID: other)))
        #expect(mismatchResult == .failure(.directSenderMismatch(boundPeerID: bound, claimedSenderID: sender)))
        #expect(localContext.receivedFromPeerID == sender)
    }

    @Test("RSR flag is accepted only for gossip-served broadcast types and syncable fragments")
    func rsrAllowlistAcceptsOnlyGossipServedTypesAndBroadcastPayloads() throws {
        let local = PeerID(str: "0011223344556677")
        let bound = PeerID(str: "1122334455667788")
        let author = PeerID(str: "8899aabbccddeeff")
        let nowMs: UInt64 = 1_000_000

        let syncableTypes: [MessageType] = [
            .announce, .message, .fileTransfer, .boardPost, .prekeyBundle, .groupMessage
        ]
        let nonSyncableTypes: [MessageType] = [
            .leave, .courierEnvelope, .noiseHandshake, .noiseEncrypted,
            .requestSync, .ping, .pong, .nostrCarrier, .voiceFrame, .announceV2
        ]

        func makeFragmentWrapping(originalType: UInt8, recipient: PeerID?) -> BitchatPacket {
            var payload = Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44])
            payload.append(contentsOf: [0x00, 0x00, 0x00, 0x02, originalType, 0x55, 0x66])
            var pkt = BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: author.routingData ?? Data(),
                recipientID: recipient?.routingData,
                timestamp: 1,
                payload: payload,
                signature: nil,
                ttl: 0
            )
            pkt.isRSR = true
            return pkt
        }

        for type in syncableTypes {
            var broadcast = makePacket(type: type, sender: author, recipient: nil, timestamp: 1, ttl: 0)
            broadcast.isRSR = true
            let broadcastContext = try #require(success(BLEIngressPacketGuard.evaluate(
                packet: broadcast,
                claimedSenderID: author,
                boundPeerID: bound,
                localPeerID: local,
                directAnnounceTTL: 7,
                nowMs: nowMs,
                isValidSyncResponse: { $0 == bound }
            )))
            #expect(broadcastContext.validationPeerID == bound)

            // Directed non-fragment packets are never served by gossip sync.
            var directed = makePacket(type: type, sender: author, recipient: local, timestamp: 1, ttl: 0)
            directed.isRSR = true
            #expect(BLEIngressPacketGuard.evaluate(
                packet: directed,
                claimedSenderID: author,
                boundPeerID: bound,
                localPeerID: local,
                directAnnounceTTL: 7,
                nowMs: nowMs,
                isValidSyncResponse: { _ in true }
            ) == .failure(.invalidRSR(peerID: bound)))

            // Outer RSR fragments may be either broadcast or unicast-directed to the requester.
            for fragmentRecipient in [nil, local] as [PeerID?] {
                let fragment = makeFragmentWrapping(originalType: type.rawValue, recipient: fragmentRecipient)
                let fragmentContext = try #require(success(BLEIngressPacketGuard.evaluate(
                    packet: fragment,
                    claimedSenderID: author,
                    boundPeerID: bound,
                    localPeerID: local,
                    directAnnounceTTL: 7,
                    nowMs: nowMs,
                    isValidSyncResponse: { $0 == bound }
                )))
                #expect(fragmentContext.validationPeerID == bound)
            }

            // Foreign-directed outer RSR fragments (e.g. directed sync fallback for another peer)
            // must be rejected at ingress before touching the local sync window or assembly buffer.
            let foreignPeer = PeerID(str: "fedcba9876543210")
            var foreignQueries = 0
            let foreignFragment = makeFragmentWrapping(originalType: type.rawValue, recipient: foreignPeer)
            #expect(BLEIngressPacketGuard.evaluate(
                packet: foreignFragment,
                claimedSenderID: author,
                boundPeerID: bound,
                localPeerID: local,
                directAnnounceTTL: 7,
                nowMs: nowMs,
                isValidSyncResponse: { _ in
                    foreignQueries += 1
                    return true
                }
            ) == .failure(.invalidRSR(peerID: bound)))
            #expect(foreignQueries == 0)

            // Wire RSR frames are strictly link-local (ttl == 0); nonzero TTLs must not
            // enter the pipeline, trigger direct-announce binding, or relay multi-hop.
            for nonzeroTTL: UInt8 in [1, 3, 7] {
                var relayedRSR = makePacket(type: type, sender: author, recipient: nil, timestamp: 1, ttl: nonzeroTTL)
                relayedRSR.isRSR = true
                var ttlQueries = 0
                #expect(BLEIngressPacketGuard.evaluate(
                    packet: relayedRSR,
                    claimedSenderID: author,
                    boundPeerID: bound,
                    localPeerID: local,
                    directAnnounceTTL: 7,
                    nowMs: nowMs,
                    isValidSyncResponse: { _ in
                        ttlQueries += 1
                        return true
                    }
                ) == .failure(.invalidRSR(peerID: bound)))
                #expect(ttlQueries == 0)

                var relayedFragment = makeFragmentWrapping(originalType: type.rawValue, recipient: local)
                relayedFragment.ttl = nonzeroTTL
                #expect(BLEIngressPacketGuard.evaluate(
                    packet: relayedFragment,
                    claimedSenderID: author,
                    boundPeerID: bound,
                    localPeerID: local,
                    directAnnounceTTL: 7,
                    nowMs: nowMs,
                    isValidSyncResponse: { _ in
                        ttlQueries += 1
                        return true
                    }
                ) == .failure(.invalidRSR(peerID: bound)))
                #expect(ttlQueries == 0)
            }
        }

        // Malformed RSR fragment headers (empty chunk data, total == 0, index >= total)
        // must fail before consulting or sliding RequestSyncManager.
        let malformedFragmentPayloads: [Data] = [
            Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44, 0x00, 0x00, 0x00, 0x02, MessageType.fileTransfer.rawValue]),
            Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44, 0x00, 0x00, 0x00, 0x00, MessageType.fileTransfer.rawValue, 0x01]),
            Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44, 0x00, 0x02, 0x00, 0x02, MessageType.fileTransfer.rawValue, 0x01])
        ]
        for badPayload in malformedFragmentPayloads {
            var malformedQueries = 0
            let badFragment = BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: author.routingData ?? Data(),
                recipientID: local.routingData,
                timestamp: 1,
                payload: badPayload,
                signature: nil,
                ttl: 0,
                isRSR: true
            )
            #expect(BLEIngressPacketGuard.evaluate(
                packet: badFragment,
                claimedSenderID: author,
                boundPeerID: bound,
                localPeerID: local,
                directAnnounceTTL: 7,
                nowMs: nowMs,
                isValidSyncResponse: { _ in
                    malformedQueries += 1
                    return true
                }
            ) == .failure(.invalidRSR(peerID: bound)))
            #expect(malformedQueries == 0)
        }

        for type in nonSyncableTypes {
            var packet = makePacket(type: type, sender: author, recipient: nil, timestamp: 1, ttl: 0)
            packet.isRSR = true
            #expect(rejection(BLEIngressPacketGuard.validatePayload(
                packet,
                from: bound,
                nowMs: nowMs,
                isValidSyncResponse: { _ in true }
            )) == .invalidRSR(peerID: bound))

            let fragment = makeFragmentWrapping(originalType: type.rawValue, recipient: local)
            #expect(rejection(BLEIngressPacketGuard.validatePayload(
                fragment,
                from: bound,
                nowMs: nowMs,
                isValidSyncResponse: { _ in true }
            )) == .invalidRSR(peerID: bound))
        }
    }

    private func rejection(_ result: Result<Void, BLEIngressPacketGuard.Rejection>) -> BLEIngressPacketGuard.Rejection? {
        guard case .failure(let error) = result else { return nil }
        return error
    }

    private func makePacket(
        type: MessageType = .message,
        sender: PeerID,
        recipient: PeerID? = nil,
        timestamp: UInt64,
        ttl: UInt8 = 3
    ) -> BitchatPacket {
        BitchatPacket(
            type: type.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: recipient?.routingData,
            timestamp: timestamp,
            payload: Data([0x01, 0x02, 0x03]),
            signature: nil,
            ttl: ttl
        )
    }

    private func success(_ result: Result<BLEIngressPacketContext, BLEIngressPacketGuard.Rejection>) -> BLEIngressPacketContext? {
        guard case .success(let context) = result else { return nil }
        return context
    }
}
