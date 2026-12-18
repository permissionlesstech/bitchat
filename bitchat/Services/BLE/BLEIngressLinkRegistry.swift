import BitFoundation
import Foundation

enum BLEIngressLinkID: Hashable, Equatable {
    case peripheral(String)
    case central(String)
}

struct BLEIngressPacketContext: Equatable {
    let receivedFromPeerID: PeerID
    let validationPeerID: PeerID
}

struct BLEIngressLinkRecord: Equatable {
    let link: BLEIngressLinkID
    let peerID: PeerID
    let timestamp: ContinuousClock.Instant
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
    private var lastNow: ContinuousClock.Instant?

    var isEmpty: Bool {
        ingressByMessageID.isEmpty
    }

    mutating func removeAll() {
        ingressByMessageID.removeAll()
        additionalByMessageID.removeAll()
        lastNow = nil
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
        now: ContinuousClock.Instant = ContinuousClock.now,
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
        now: ContinuousClock.Instant = ContinuousClock.now,
        lifetime: TimeInterval
    ) -> Bool {
        let clampedNow = advanceClock(to: now)
        let windowSeconds = Self.sanitizedLifetime(lifetime)
        if let existing = ingressByMessageID[messageID],
           Self.elapsedSeconds(from: existing.timestamp, to: clampedNow) <= windowSeconds {
            var additional = additionalByMessageID[messageID] ?? AdditionalIngress()
            additional.links.insert(link)
            additional.peerIDs.insert(peerID)
            additionalByMessageID[messageID] = additional
            return false
        }

        ingressByMessageID[messageID] = BLEIngressLinkRecord(link: link, peerID: peerID, timestamp: clampedNow)
        additionalByMessageID.removeValue(forKey: messageID)
        return true
    }

    mutating func prune(
        now: ContinuousClock.Instant = ContinuousClock.now,
        lifetime: TimeInterval = TransportConfig.bleIngressRecordLifetimeSeconds
    ) {
        let clampedNow = advanceClock(to: now)
        let windowSeconds = Self.sanitizedLifetime(lifetime)
        ingressByMessageID = ingressByMessageID.filter {
            Self.elapsedSeconds(from: $0.value.timestamp, to: clampedNow) <= windowSeconds
        }
        if !additionalByMessageID.isEmpty {
            additionalByMessageID = additionalByMessageID.filter { ingressByMessageID[$0.key] != nil }
        }
        if ingressByMessageID.isEmpty {
            lastNow = nil
        }
    }

    private mutating func advanceClock(to now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let clamped = max(lastNow ?? now, now)
        lastNow = clamped
        return clamped
    }

    private static func sanitizedLifetime(_ lifetime: TimeInterval) -> TimeInterval {
        lifetime.isNaN ? 0 : max(0, lifetime)
    }

    private static func elapsedSeconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> TimeInterval {
        let parts = start.duration(to: end).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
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
        return .success(BLEIngressPacketContext(
            receivedFromPeerID: receivedFromPeerID,
            validationPeerID: validationPeerID
        ))
    }

    static func messageID(for packet: BitchatPacket) -> String {
        let senderID = packet.senderID.hexEncodedString()
        let digestPrefix = packet.payload.sha256PrefixHex(bytes: 4)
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
        packet.type == MessageType.announce.rawValue && packet.ttl == directAnnounceTTL
    }

    private static func isSelfAuthoredSyncResponse(_ packet: BitchatPacket) -> Bool {
        packet.isRSR && packet.ttl == 0
    }
}

/// Monotonic-TTL cache of recently signature-verified direct announces (`messageID -> owner`).
///
/// Using `ContinuousClock` ensures wall-clock NTP steps can neither stretch the
/// secondary-link binding window nor drop legitimate dual-link deliveries early.
struct BLEVerifiedDirectAnnounceCache {
    private var cache: BoundedCache<String, PeerID>
    private let origin: ContinuousClock.Instant
    private var lastNowSeconds: TimeInterval = -.infinity

    init(
        capacity: Int = 256,
        ttl: TimeInterval = 60,
        origin: ContinuousClock.Instant = ContinuousClock.now
    ) {
        let sanitizedTTL = ttl.isNaN ? 0 : max(0, ttl)
        self.cache = BoundedCache(capacity: max(1, capacity), ttl: sanitizedTTL)
        self.origin = origin
    }

    mutating func record(
        messageID: String,
        owner: PeerID,
        now: ContinuousClock.Instant = ContinuousClock.now
    ) {
        let nowSeconds = advanceSeconds(to: now)
        cache.set(
            messageID,
            value: owner,
            now: Date(timeIntervalSinceReferenceDate: nowSeconds),
            refreshOrder: true
        )
    }

    mutating func owner(
        for messageID: String,
        now: ContinuousClock.Instant = ContinuousClock.now
    ) -> PeerID? {
        let nowSeconds = advanceSeconds(to: now)
        return cache.value(for: messageID, nowSeconds: nowSeconds)
    }

    mutating func pruneExpired(now: ContinuousClock.Instant = ContinuousClock.now) {
        let nowSeconds = advanceSeconds(to: now)
        cache.pruneExpiredFast(nowSeconds: nowSeconds)
        if cache.count == 0 {
            lastNowSeconds = -.infinity
        }
    }

    mutating func removeAll() {
        cache.removeAll()
        lastNowSeconds = -.infinity
    }

    var countForTesting: Int {
        cache.count
    }

    private func rawSeconds(at now: ContinuousClock.Instant) -> TimeInterval {
        let parts = origin.duration(to: now).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private mutating func advanceSeconds(to now: ContinuousClock.Instant) -> TimeInterval {
        let clamped = max(lastNowSeconds, rawSeconds(at: now))
        lastNowSeconds = clamped
        return clamped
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

        switch validatePayload(
            packet,
            from: context.validationPeerID,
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

    static func isPermittedRSRPacket(_ packet: BitchatPacket) -> Bool {
        if packet.type == MessageType.fragment.rawValue {
            guard let originalType = BLEFragmentHeader.originalType(in: packet.payload) else {
                return false
            }
            return SyncTypeFlags.isGossipServedPayloadType(originalType)
        }
        return SyncTypeFlags.isGossipServedPayloadType(packet.type)
            && BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID)
    }

    static func validatePayload(
        _ packet: BitchatPacket,
        from peerID: PeerID,
        nowMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000),
        maxTimestampSkewMs: UInt64 = TransportConfig.bleMaxTimestampSkewMs,
        isValidSyncResponse: (PeerID) -> Bool
    ) -> Result<Void, Rejection> {
        let packetTime = packet.timestamp
        if packet.isRSR {
            guard isPermittedRSRPacket(packet),
                  isValidSyncResponse(peerID) else {
                return .failure(.invalidRSR(peerID: peerID))
            }
            guard packetTime <= nowMs || packetTime - nowMs <= maxTimestampSkewMs else {
                return .failure(.timestampSkew(peerID: peerID, skewMs: packetTime - nowMs, maxSkewMs: maxTimestampSkewMs))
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
