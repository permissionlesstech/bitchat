import BitFoundation
import Foundation

struct BLEPendingPrivateMessage: Equatable {
    let content: String
    let messageID: String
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
    private var typedPayloadHead: [PeerID: Int] = [:]

    var isEmpty: Bool {
        privateMessagesByPeerID.isEmpty && typedPayloadsByPeerID.isEmpty
    }

    mutating func removeAll() {
        privateMessagesByPeerID.removeAll()
        typedPayloadsByPeerID.removeAll()
        typedPayloadHead.removeAll()
    }

    mutating func appendPrivateMessage(content: String, messageID: String, for peerID: PeerID) {
        privateMessagesByPeerID[peerID, default: []].append(BLEPendingPrivateMessage(content: content, messageID: messageID))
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
        var head = typedPayloadHead[peerID] ?? 0
        // Deduplicate identical control payloads (e.g. repeated read/delivery
        // receipts queued before handshake completion).
        if transferId == nil, queue[head...].contains(entry) {
            return nil
        }
        queue.append(entry)
        var evicted: BLEPendingTypedPayload?
        if queue.count &- head > Self.maxTypedPayloadsPerPeer {
            // Prefer evicting the oldest non-media control payload over an
            // in-flight media transfer tracked by TransferProgressManager.
            if let controlIndex = queue[head...].firstIndex(where: { $0.transferId == nil }) {
                evicted = queue.remove(at: controlIndex)
            } else {
                evicted = queue[head]
                // Drop the file bytes now. The slot stays until compaction, but
                // cancellation only searches the live suffix, so a later
                // remove would never release this payload.
                queue[head] = BLEPendingTypedPayload(payload: Data(), transferId: nil)
                head += 1
            }
            if head > 0, head &* 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
        }
        typedPayloadHead[peerID] = head
        typedPayloadsByPeerID[peerID] = queue
        return evicted
    }

    mutating func takeTypedPayloads(for peerID: PeerID) -> [BLEPendingTypedPayload] {
        let head = typedPayloadHead[peerID] ?? 0
        let payloads = Array((typedPayloadsByPeerID[peerID] ?? []).dropFirst(head))
        typedPayloadsByPeerID.removeValue(forKey: peerID)
        typedPayloadHead.removeValue(forKey: peerID)
        return payloads
    }

    func containsTypedPayload(transferId: String) -> Bool {
        typedPayloadsByPeerID.contains { peerID, payloads in
            payloads.dropFirst(typedPayloadHead[peerID] ?? 0).contains { $0.transferId == transferId }
        }
    }

    #if DEBUG
    func typedPayloadCount(for peerID: PeerID) -> Int {
        max(0, (typedPayloadsByPeerID[peerID]?.count ?? 0) - (typedPayloadHead[peerID] ?? 0))
    }
    #endif

    @discardableResult
    mutating func removeTypedPayload(transferId: String) -> Bool {
        for peerID in Array(typedPayloadsByPeerID.keys) {
            let head = typedPayloadHead[peerID] ?? 0
            guard var payloads = typedPayloadsByPeerID[peerID],
                  let index = payloads[head...].firstIndex(where: { $0.transferId == transferId }) else {
                continue
            }
            payloads.remove(at: index)
            if payloads.count <= head {
                typedPayloadsByPeerID.removeValue(forKey: peerID)
                typedPayloadHead.removeValue(forKey: peerID)
            } else {
                typedPayloadsByPeerID[peerID] = payloads
            }
            return true
        }
        return false
    }
}
