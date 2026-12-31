import BitFoundation
import Foundation

enum BLEIngressLinkID: Hashable, Equatable {
    case peripheral(String)
    case central(String)
}

struct BLEIngressPacketContext: Equatable {
    let receivedFromPeerID: PeerID
    let validationPeerID: PeerID
    let syncActivityResponderID: PeerID?

    init(
        receivedFromPeerID: PeerID,
        validationPeerID: PeerID,
        syncActivityResponderID: PeerID? = nil
    ) {
        self.receivedFromPeerID = receivedFromPeerID
        self.validationPeerID = validationPeerID
        self.syncActivityResponderID = syncActivityResponderID
    }
}

struct BLEIngressLinkRecord: Equatable {
    let link: BLEIngressLinkID
    let peerID: PeerID
    let timestamp: Date
}

enum BLEIngressRejection: Error, Equatable {
    case selfLoopback(packetType: UInt8)
    case directSenderMismatch(boundPeerID: PeerID, claimedSenderID: PeerID)
    case foreignRequestSync(recipientID: PeerID)
}

struct BLEIngressLinkRegistry {
    private struct AdditionalIngress {
        var links: Set<BLEIngressLinkID> = []
        var peerIDs: Set<PeerID> = []
    }

    private var ingressByMessageID: [String: BLEIngressLinkRecord] = [:]
    private var additionalByMessageID: [String: AdditionalIngress] = [:]

    var isEmpty: Bool {
        ingressByMessageID.isEmpty
    }

    mutating func removeAll() {
        ingressByMessageID.removeAll()
        additionalByMessageID.removeAll()
    }

    func record(for packet: BitchatPacket) -> BLEIngressLinkRecord? {
        ingressByMessageID[Self.messageID(for: packet)]
    }

    func record(forMessageID messageID: String) -> BLEIngressLinkRecord? {
        ingressByMessageID[messageID]
    }

    func link(for packet: BitchatPacket) -> BLEIngressLinkID? {
        record(for: packet)?.link
    }

    func peerID(for packet: BitchatPacket) -> PeerID? {
        record(for: packet)?.peerID
    }

    /// Every ingress link that has delivered this packet within its tracking
    /// window (primary arrival plus any secondary copies). Relays exclude all
    /// of them so a copy arriving during the jitter window is not echoed back.
    func allLinks(for packet: BitchatPacket) -> Set<BLEIngressLinkID> {
        allLinks(forMessageID: Self.messageID(for: packet))
    }

    func allLinks(forMessageID messageID: String) -> Set<BLEIngressLinkID> {
        guard let primary = ingressByMessageID[messageID] else { return [] }
        var links = additionalByMessageID[messageID]?.links ?? []
        links.insert(primary.link)
        return links
    }

    /// Every peer that has delivered this packet within its tracking window.
    func allPeerIDs(for packet: BitchatPacket) -> Set<PeerID> {
        allPeerIDs(forMessageID: Self.messageID(for: packet))
    }

    func allPeerIDs(forMessageID messageID: String) -> Set<PeerID> {
        guard let primary = ingressByMessageID[messageID] else { return [] }
        var peers = additionalByMessageID[messageID]?.peerIDs ?? []
        peers.insert(primary.peerID)
        return peers
    }

    @discardableResult
    mutating func recordIfNew(
        _ packet: BitchatPacket,
        link: BLEIngressLinkID,
        peerID: PeerID,
        now: Date = Date(),
        lifetime: TimeInterval
    ) -> Bool {
        recordIfNew(
            messageID: Self.messageID(for: packet),
            link: link,
            peerID: peerID,
            now: now,
            lifetime: lifetime
        )
    }

    @discardableResult
    mutating func recordIfNew(
        messageID: String,
        link: BLEIngressLinkID,
        peerID: PeerID,
        now: Date = Date(),
        lifetime: TimeInterval
    ) -> Bool {
        if let existing = ingressByMessageID[messageID],
           now.timeIntervalSince(existing.timestamp) <= lifetime {
            var additional = additionalByMessageID[messageID] ?? AdditionalIngress()
            additional.links.insert(link)
            additional.peerIDs.insert(peerID)
            additionalByMessageID[messageID] = additional
            return false
        }

        ingressByMessageID[messageID] = BLEIngressLinkRecord(link: link, peerID: peerID, timestamp: now)
        additionalByMessageID.removeValue(forKey: messageID)
        return true
    }

    mutating func prune(before cutoff: Date) {
        ingressByMessageID = ingressByMessageID.filter { $0.value.timestamp >= cutoff }
        if !additionalByMessageID.isEmpty {
            additionalByMessageID = additionalByMessageID.filter { ingressByMessageID[$0.key] != nil }
        }
    }

    static func packetContext(
        for packet: BitchatPacket,
        claimedSenderID: PeerID,
        boundPeerID: PeerID?,
        localPeerID: PeerID,
        directAnnounceTTL: UInt8
    ) -> Result<BLEIngressPacketContext, BLEIngressRejection> {
        if claimedSenderID == localPeerID,
           !isSelfAuthoredSyncResponse(packet) {
            return .failure(.selfLoopback(packetType: packet.type))
        }

        // A directed REQUEST_SYNC (or a fragment carrying one) is link-local to
        // its intended recipient. Drop requests addressed to another peer at
        // ingress before dedup, fragment assembly, or sync processing.
        if isRequestSyncEnvelope(packet),
           let recipientID = packet.recipientID,
           !BLEPacketFreshnessPolicy.isBroadcastRecipient(recipientID) {
            let targetPeer = PeerID(hexData: recipientID)
            if targetPeer != localPeerID {
                return .failure(.foreignRequestSync(recipientID: targetPeer))
            }
        }

        if let boundPeerID, boundPeerID != claimedSenderID {
            if requiresDirectSenderBinding(packet) {
                return .failure(.directSenderMismatch(boundPeerID: boundPeerID, claimedSenderID: claimedSenderID))
            }
            // A direct announce claiming a new sender on a bound link is either
            // a spoof or a legitimate peer-ID rotation on a connection that
            // outlived the old ID. Attribute it to the claimed sender and let
            // it through: announces are self-authenticating, and only a
            // signature-verified announce may rebind the link (BLEService).
            if isDirectAnnounce(packet, directAnnounceTTL: directAnnounceTTL) {
                return .success(BLEIngressPacketContext(
                    receivedFromPeerID: claimedSenderID,
                    validationPeerID: claimedSenderID
                ))
            }
        }

        let receivedFromPeerID = boundPeerID ?? claimedSenderID
        let validationPeerID = packet.isRSR ? receivedFromPeerID : claimedSenderID
        let syncActivityResponderID: PeerID?
        if packet.isRSR {
            if let boundPeerID {
                syncActivityResponderID = boundPeerID
            } else if claimedSenderID != localPeerID, authenticatesOuterSender(packet) {
                syncActivityResponderID = claimedSenderID
            } else {
                syncActivityResponderID = nil
            }
        } else {
            syncActivityResponderID = nil
        }
        return .success(BLEIngressPacketContext(
            receivedFromPeerID: receivedFromPeerID,
            validationPeerID: validationPeerID,
            syncActivityResponderID: syncActivityResponderID
        ))
    }

    /// The identity shared by duplicate suppression, ingress tracking and
    /// relay scheduling, all of which run before a packet is authenticated.
    /// The digest covers every field a relay leaves unchanged, which
    /// includes all that a signature or a Noise session authenticates. A
    /// copy with a stripped signature, another recipient or another route is
    /// therefore a different packet here: it is judged on its own, and the
    /// real packet is still accepted and relayed when it arrives. Eight
    /// digest bytes put a matching forgery out of reach while the packet is
    /// still in flight.
    static func messageID(for packet: BitchatPacket) -> String {
        let senderID = packet.senderID.hexEncodedString()
        let digestPrefix = packet.relayInvariantDigestHex(bytes: 8)
        return "\(senderID)-\(packet.timestamp)-\(packet.type)-\(digestPrefix)"
    }

    private static func isRequestSyncEnvelope(_ packet: BitchatPacket) -> Bool {
        if packet.type == MessageType.requestSync.rawValue {
            return true
        }
        return packet.type == MessageType.fragment.rawValue
            && BLEFragmentHeader.originalType(in: packet.payload) == MessageType.requestSync.rawValue
    }

    private static func requiresDirectSenderBinding(_ packet: BitchatPacket) -> Bool {
        // REQUEST_SYNC is never relayed, so on a bound link the claimed sender
        // must be the link peer — it elicits a full store replay, and the
        // response is addressed to whoever the sender claims to be.
        isRequestSyncEnvelope(packet)
    }

    static func isDirectAnnounce(_ packet: BitchatPacket, directAnnounceTTL: UInt8) -> Bool {
        packet.type == MessageType.announce.rawValue
            && packet.ttl == directAnnounceTTL
            && !packet.isRSR
    }

    private static func isSelfAuthoredSyncResponse(_ packet: BitchatPacket) -> Bool {
        packet.isRSR && packet.ttl == 0
    }

    private static func authenticatesOuterSender(_ packet: BitchatPacket) -> Bool {
        guard let messageType = MessageType(rawValue: packet.type) else {
            return false
        }
        switch messageType {
        case .announce, .message, .fileTransfer, .boardPost, .prekeyBundle:
            return true
        case .groupMessage, .fragment, .leave, .noiseHandshake, .noiseEncrypted,
             .requestSync, .courierEnvelope, .ping, .pong, .nostrCarrier,
             .voiceFrame, .announceV2:
            return false
        }
    }
}


// MARK: - Ingress Packet Guard

enum BLEIngressPacketGuard {
    enum Rejection: Error, Equatable {
        case selfLoopback(packetType: UInt8)
        case directSenderMismatch(boundPeerID: PeerID, claimedSenderID: PeerID)
        case foreignRequestSync(recipientID: PeerID)
        case invalidRSR(peerID: PeerID)
        case timestampSkew(peerID: PeerID, skewMs: UInt64, maxSkewMs: UInt64)
    }

    static func evaluate(
        packet: BitchatPacket,
        claimedSenderID: PeerID,
        boundPeerID: PeerID?,
        localPeerID: PeerID,
        directAnnounceTTL: UInt8,
        nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000),
        maxTimestampSkewMs: UInt64 = TransportConfig.bleMaxTimestampSkewMs,
        isValidSyncResponse: (PeerID) -> Bool
    ) -> Result<BLEIngressPacketContext, Rejection> {
        let contextResult = BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: claimedSenderID,
            boundPeerID: boundPeerID,
            localPeerID: localPeerID,
            directAnnounceTTL: directAnnounceTTL
        )

        let context: BLEIngressPacketContext
        switch contextResult {
        case .success(let acceptedContext):
            context = acceptedContext
        case .failure(.selfLoopback(let packetType)):
            return .failure(.selfLoopback(packetType: packetType))
        case .failure(.directSenderMismatch(let boundPeerID, let claimedSenderID)):
            return .failure(.directSenderMismatch(boundPeerID: boundPeerID, claimedSenderID: claimedSenderID))
        case .failure(.foreignRequestSync(let recipientID)):
            return .failure(.foreignRequestSync(recipientID: recipientID))
        }

        if packet.isRSR, packet.ttl != 0 {
            return .failure(.invalidRSR(peerID: context.validationPeerID))
        }

        switch validatePayload(
            packet,
            from: context.validationPeerID,
            localPeerID: localPeerID,
            nowMs: nowMs,
            maxTimestampSkewMs: maxTimestampSkewMs,
            isValidSyncResponse: isValidSyncResponse
        ) {
        case .success:
            return .success(context)
        case .failure(let rejection):
            return .failure(rejection)
        }
    }

    static func isPermittedRSRPacket(_ packet: BitchatPacket, localPeerID: PeerID? = nil) -> Bool {
        if packet.type == MessageType.fragment.rawValue {
            guard let header = BLEFragmentHeader(packet: packet),
                  SyncTypeFlags.isGossipServedPayloadType(header.originalType) else {
                return false
            }
            if !header.isBroadcastFragment, let localPeerID {
                guard let recipientID = packet.recipientID,
                      recipientID.count == 8,
                      PeerID(hexData: recipientID) == localPeerID else {
                    return false
                }
            }
            return true
        }
        return SyncTypeFlags.isGossipServedPayloadType(packet.type)
            && BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
    }

    static func validatePayload(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        localPeerID: PeerID? = nil,
        nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000),
        maxTimestampSkewMs: UInt64 = TransportConfig.bleMaxTimestampSkewMs,
        isValidSyncResponse: (PeerID) -> Bool
    ) -> Result<Void, Rejection> {
        let packetTime = packet.timestamp
        if packet.isRSR {
            guard isPermittedRSRPacket(packet, localPeerID: localPeerID) else {
                return .failure(.invalidRSR(peerID: peerID))
            }
            guard packetTime <= nowMs || packetTime - nowMs <= maxTimestampSkewMs else {
                return .failure(.timestampSkew(peerID: peerID, skewMs: packetTime - nowMs, maxSkewMs: maxTimestampSkewMs))
            }
            guard isValidSyncResponse(peerID) else {
                return .failure(.invalidRSR(peerID: peerID))
            }
            return .success(())
        }

        let skew = packetTime > nowMs ? packetTime - nowMs : nowMs - packetTime
        guard skew <= maxTimestampSkewMs else {
            return .failure(.timestampSkew(peerID: peerID, skewMs: skew, maxSkewMs: maxTimestampSkewMs))
        }

        return .success(())
    }
}
