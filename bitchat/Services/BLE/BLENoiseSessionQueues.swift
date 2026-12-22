import BitFoundation
import Foundation

struct BLEPendingPrivateMessage: Equatable {
    let content: String
    let messageID: String
    let expiresAt: Date
    var handoff: PrivateMessageHandoff?
}

struct BLEPendingTypedPayload: Equatable {
    let payload: Data
    /// Present for app-initiated media so handshake queuing preserves the
    /// fragment scheduler's progress/cancellation identity.
    let transferId: String?
}

struct BLENoiseSessionQueues {
    /// Bounds queued pre-handshake control/media payloads per peer so a peer
    /// that never finishes a handshake cannot grow RAM without bound.
    static let maxTypedPayloadsPerPeer = 128

    struct RateLimitedDrain {
        let generation: UUID
        var retryEvicted: (@MainActor @Sendable () -> Void)?
    }

    private var privateMessagesByPeerID: [PeerID: [BLEPendingPrivateMessage]] = [:]
    var rateLimitedDrains: [PeerID: RateLimitedDrain] = [:]
    private var typedPayloadsByPeerID: [PeerID: [BLEPendingTypedPayload]] = [:]

    var isEmpty: Bool {
        privateMessagesByPeerID.isEmpty && typedPayloadsByPeerID.isEmpty
    }

    mutating func removeAll() {
        privateMessagesByPeerID.removeAll()
        rateLimitedDrains.removeAll()
        typedPayloadsByPeerID.removeAll()
    }

    /// Reconnects can hand off the same message repeatedly before a handshake.
    /// Keep its original FIFO position and deadline across those flushes.
    mutating func appendPrivateMessage(
        content: String,
        messageID: String,
        for peerID: PeerID,
        expiresAt: Date = Date().addingTimeInterval(PrivateMessageRetention.lifetime),
        handoff: PrivateMessageHandoff? = nil,
        now: Date = Date()
    ) {
        guard expiresAt >= now else { return }
        // Even a live secure send can park here until the next rate window.
        handoff?.markQueued()
        let peer = peerID.toShort()
        var messages = privateMessagesByPeerID[peer] ?? []
        messages.removeAll { $0.expiresAt < now }
        if let index = messages.firstIndex(where: { $0.messageID == messageID }) {
            // A repeated flush replaces the router's handle, keeping FIFO and expiry.
            messages[index].handoff = handoff
            privateMessagesByPeerID[peer] = messages
            return
        }
        messages.append(BLEPendingPrivateMessage(
            content: content, messageID: messageID, expiresAt: expiresAt, handoff: handoff
        ))
        if messages.count > PrivateMessageRetention.maxMessagesPerPeer {
            evict(messages.removeFirst(), for: peer)
        }
        privateMessagesByPeerID[peer] = messages
    }

    private mutating func evict(_ message: BLEPendingPrivateMessage, for peer: PeerID) {
        guard let handoff = message.handoff else { return }
        handoff.markEvicted()
        // Authentication normally wakes the router. If a burst fills the
        // queue again afterwards, wake it once when the rate window clears.
        rateLimitedDrains[peer]?.retryEvicted = handoff.retryEvicted
    }

    mutating func removePrivateMessage(_ messageID: String, for peerID: PeerID) {
        let peer = peerID.toShort()
        privateMessagesByPeerID[peer]?.removeAll { $0.messageID == messageID }
        if privateMessagesByPeerID[peer]?.isEmpty == true {
            privateMessagesByPeerID.removeValue(forKey: peer)
        }
    }

    mutating func pruneExpiredPrivateMessages(now: Date) {
        for peer in Array(privateMessagesByPeerID.keys) {
            privateMessagesByPeerID[peer]?.removeAll { $0.expiresAt < now }
            if privateMessagesByPeerID[peer]?.isEmpty == true {
                privateMessagesByPeerID.removeValue(forKey: peer)
            }
        }
    }

    mutating func takePrivateMessages(for peerID: PeerID, now: Date = Date()) -> [BLEPendingPrivateMessage] {
        let messages = privateMessagesByPeerID.removeValue(forKey: peerID.toShort()) ?? []
        return messages.filter { $0.expiresAt >= now }
    }

    mutating func prependPrivateMessages(_ messages: [BLEPendingPrivateMessage], for peerID: PeerID, now: Date = Date()) {
        guard !messages.isEmpty else { return }
        let peer = peerID.toShort()
        let newer = privateMessagesByPeerID.removeValue(forKey: peer) ?? []
        var seen = Set<String>()
        let retained = (messages + newer).filter { $0.expiresAt >= now && seen.insert($0.messageID).inserted }
        if !retained.isEmpty {
            for entry in retained.dropLast(PrivateMessageRetention.maxMessagesPerPeer) {
                evict(entry, for: peer)
            }
            privateMessagesByPeerID[peer] = Array(retained.suffix(PrivateMessageRetention.maxMessagesPerPeer))
        }
    }

    @discardableResult
    mutating func appendTypedPayload(
        _ payload: Data,
        transferId: String? = nil,
        for peerID: PeerID
    ) -> BLEPendingTypedPayload? {
        let peer = peerID.toShort()
        let entry = BLEPendingTypedPayload(payload: payload, transferId: transferId)
        var queue = typedPayloadsByPeerID[peer] ?? []
        // Deduplicate identical control payloads (e.g. repeated read/delivery
        // receipts queued before handshake completion).
        if transferId == nil, queue.contains(entry) {
            return nil
        }
        queue.append(entry)
        var evicted: BLEPendingTypedPayload?
        if queue.count > Self.maxTypedPayloadsPerPeer {
            // Prefer evicting the oldest non-media control payload over an
            // in-flight media transfer tracked by TransferProgressManager.
            if let controlIndex = queue.firstIndex(where: { $0.transferId == nil }) {
                evicted = queue.remove(at: controlIndex)
            } else {
                evicted = queue.removeFirst()
            }
        }
        typedPayloadsByPeerID[peer] = queue
        return evicted
    }

    mutating func discardNostrRouteExchanges() {
        for peerID in Array(typedPayloadsByPeerID.keys) {
            let remaining = typedPayloadsByPeerID[peerID]?.filter {
                $0.payload.first != NoisePayloadType.nostrRouteExchange.rawValue
            } ?? []
            typedPayloadsByPeerID[peerID] = remaining.isEmpty ? nil : remaining
        }
    }

    mutating func takeTypedPayloads(for peerID: PeerID) -> [BLEPendingTypedPayload] {
        typedPayloadsByPeerID.removeValue(forKey: peerID.toShort()) ?? []
    }

    func containsTypedPayload(transferId: String) -> Bool {
        typedPayloadsByPeerID.values.contains { payloads in
            payloads.contains { $0.transferId == transferId }
        }
    }

    #if DEBUG
    func typedPayloadCount(for peerID: PeerID) -> Int {
        typedPayloadsByPeerID[peerID.toShort()]?.count ?? 0
    }
    #endif

    @discardableResult
    mutating func removeTypedPayload(transferId: String) -> Bool {
        for peerID in Array(typedPayloadsByPeerID.keys) {
            guard var payloads = typedPayloadsByPeerID[peerID],
                  let index = payloads.firstIndex(where: { $0.transferId == transferId }) else {
                continue
            }
            payloads.remove(at: index)
            typedPayloadsByPeerID[peerID] = payloads.isEmpty ? nil : payloads
            return true
        }
        return false
    }

    mutating func removeTriBandPayloads(for peerID: PeerID) {
        let shortPeer = peerID.toShort()
        guard var payloads = typedPayloadsByPeerID[shortPeer] else { return }
        payloads.removeAll { NoisePayloadType.isTriBandControl(rawValue: $0.payload.first) }
        typedPayloadsByPeerID[shortPeer] = payloads.isEmpty ? nil : payloads
    }
}
