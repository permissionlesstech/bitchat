import BitFoundation
import Foundation

/// Shared local identity and channel state read by multiple ViewModel coordinators.
@MainActor
protocol ChatIdentityContext: AnyObject {
    var nickname: String { get }
    var myPeerID: PeerID { get }
    var activeChannel: ChannelID { get }
}

/// Shared single-writer direct-conversation store intents.
@MainActor
protocol ChatDirectMessageStoreContext: AnyObject {
    func privateMessages(for peerID: PeerID) -> [BitchatMessage]
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool
    func markPrivateChatRead(_ peerID: PeerID)
}

@MainActor
protocol ChatAccountConversationMigrationContext: AnyObject {
    func privateMessages(for peerID: PeerID) -> [BitchatMessage]
    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID)
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID)
    /// Keeps the handled reads of `source`'s messages handled in
    /// `destination`'s READ scope after the threads join.
    func carryReadRecords(from source: PeerID, to destination: PeerID)
    /// Rewrites `senderPeerID` from `source` to `destination` for matching messages
    /// in `destination` in one pass.
    func rewritePrivateSenderPeerID(from source: PeerID, to destination: PeerID)
}

extension ChatAccountConversationMigrationContext {
    func carryReadRecords(from source: PeerID, to destination: PeerID) {}

    func rewritePrivateSenderPeerID(from source: PeerID, to destination: PeerID) {
        for message in privateMessages(for: destination) where message.senderPeerID == source {
            upsertPrivateMessage(message.withSenderPeerID(destination), in: destination)
        }
    }

    func migrateAccountConversation(from source: PeerID, to destination: PeerID, rewritingSenderPeerIDs: Bool = true) {
        guard source != destination else { return }
        let hasMessages = !privateMessages(for: source).isEmpty
        migratePrivateChat(from: source, to: destination)
        carryReadRecords(from: source, to: destination)
        guard hasMessages, rewritingSenderPeerIDs else { return }
        // Work on the merged timeline. Its existing copy may have a newer
        // receipt than a duplicate that arrived on the other transport.
        rewritePrivateSenderPeerID(from: source, to: destination)
    }
}

/// Shared geohash/Nostr identity lookup and blocking surface.
@MainActor
protocol ChatGeohashIdentityContext: AnyObject {
    var geoNicknames: [String: String] { get }
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
}
