import BitFoundation
import Foundation

struct BLEPendingPrivateMessage: Equatable {
    let content: String
    let messageID: String
    /// Compose time kept while the message waits for a handshake. Whether it
    /// goes on the wire is decided when the queue drains, from the peer's
    /// authenticated state at that moment.
    let composeTime: Date?

    init(content: String, messageID: String, composeTime: Date? = nil) {
        self.content = content
        self.messageID = messageID
        self.composeTime = composeTime
    }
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

    private var privateMessagesByPeerID: [PeerID: [BLEPendingPrivateMessage]] = [:]
    private var typedPayloadsByPeerID: [PeerID: [BLEPendingTypedPayload]] = [:]

    var isEmpty: Bool {
        privateMessagesByPeerID.isEmpty && typedPayloadsByPeerID.isEmpty
    }

    mutating func removeAll() {
        privateMessagesByPeerID.removeAll()
        typedPayloadsByPeerID.removeAll()
    }

    mutating func appendPrivateMessage(
        content: String,
        messageID: String,
        composeTime: Date? = nil,
        for peerID: PeerID
    ) {
        privateMessagesByPeerID[peerID, default: []].append(
            BLEPendingPrivateMessage(content: content, messageID: messageID, composeTime: composeTime)
        )
    }

    mutating func takePrivateMessages(for peerID: PeerID) -> [BLEPendingPrivateMessage] {
        let messages = privateMessagesByPeerID[peerID] ?? []
        privateMessagesByPeerID.removeValue(forKey: peerID)
        return messages
    }

    mutating func prependPrivateMessages(_ messages: [BLEPendingPrivateMessage], for peerID: PeerID) {
        guard !messages.isEmpty else { return }
        privateMessagesByPeerID[peerID, default: []].insert(contentsOf: messages, at: 0)
    }

    @discardableResult
    mutating func appendTypedPayload(
        _ payload: Data,
        transferId: String? = nil,
        for peerID: PeerID
    ) -> BLEPendingTypedPayload? {
        let entry = BLEPendingTypedPayload(payload: payload, transferId: transferId)
        var queue = typedPayloadsByPeerID[peerID] ?? []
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
        typedPayloadsByPeerID[peerID] = queue
        return evicted
    }

    mutating func takeTypedPayloads(for peerID: PeerID) -> [BLEPendingTypedPayload] {
        let payloads = typedPayloadsByPeerID[peerID] ?? []
        typedPayloadsByPeerID.removeValue(forKey: peerID)
        return payloads
    }

    func containsTypedPayload(transferId: String) -> Bool {
        typedPayloadsByPeerID.values.contains { payloads in
            payloads.contains { $0.transferId == transferId }
        }
    }

    #if DEBUG
    func typedPayloadCount(for peerID: PeerID) -> Int {
        typedPayloadsByPeerID[peerID]?.count ?? 0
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
}
