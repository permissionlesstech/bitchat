import BitFoundation
import Foundation

/// A handled read (READ sent or withheld) of a message in one Nostr
/// (`nostr_`) thread. Each such thread keeps its own records, so one message
/// ID in two threads (for example one to a location key and one to the
/// account key) never shares a READ record, and a missing READ never shows
/// the sender that both threads reach one person. Mesh and Noise-key threads
/// keep using the plain message-ID records.
struct ScopedReadReceipt: Codable, Hashable, Sendable {
    /// The `nostr_` thread's peer ID string.
    let threadID: String
    let messageID: String

    /// The thread key for READ records of `peerID`'s thread, or `nil` for
    /// mesh and Noise-key threads. The thread itself is the key: it does not
    /// change when the thread later learns a geohash or an account mode.
    static func threadID(for peerID: PeerID) -> String? {
        peerID.isGeoDM ? peerID.id : nil
    }

    /// Stable order for the sealed snapshot.
    static func sorted(_ records: some Sequence<ScopedReadReceipt>) -> [ScopedReadReceipt] {
        records.sorted { ($0.threadID, $0.messageID) < ($1.threadID, $1.messageID) }
    }

    /// Message IDs in the mesh and Noise-key threads of a snapshot, keyed by
    /// peer ID string: the threads whose reads use the plain records.
    static func plainThreadMessageIDs(_ messagesByPeerID: [String: [BitchatMessage]]) -> Set<String> {
        var messageIDs = Set<String>()
        for (rawPeerID, messages) in messagesByPeerID where threadID(for: PeerID(str: rawPeerID)) == nil {
            messageIDs.formUnion(messages.map(\.id))
        }
        return messageIDs
    }

    /// Keeps the records whose thread still holds their message.
    static func retained(
        _ records: [ScopedReadReceipt],
        messageIDsByThreadID: [String: Set<String>]
    ) -> [ScopedReadReceipt] {
        records.filter { messageIDsByThreadID[$0.threadID]?.contains($0.messageID) == true }
    }
}
