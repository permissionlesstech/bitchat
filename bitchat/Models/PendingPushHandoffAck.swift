/// A push-inserted DM awaiting its first relay DELIVERED. Message IDs are
/// sender-chosen; neither a different thread nor a location key may claim it.
struct PendingPushHandoffAck: Codable, Hashable, Sendable {
    var threadID: String
    let messageID: String
    /// Only v2.2.2 snapshots lack the receiving account key.
    var recipientPubkeyHex: String?

    static func retained(
        _ records: some Sequence<Self>, messageIDsByThreadID: [String: Set<String>]
    ) -> [Self] {
        records.filter { messageIDsByThreadID[$0.threadID]?.contains($0.messageID) == true }
            .sorted {
                ($0.threadID, $0.messageID, $0.recipientPubkeyHex ?? "") <
                ($1.threadID, $1.messageID, $1.recipientPubkeyHex ?? "")
            }
    }
}
