import BitFoundation
import Foundation

struct ChatUnreadPeerContext {
    let peerID: PeerID
    let noiseKeyPeerID: PeerID?
    let nostrPeerID: PeerID?
}

enum ChatUnreadStateResolver {
    private static func shortAliasIfNoiseKey(_ peerID: PeerID) -> PeerID? {
        guard peerID.prefix == .empty || peerID.prefix == .noise,
              peerID.isNoiseKeyHex else {
            return nil
        }
        let short = peerID.toShort()
        return short != peerID ? short : nil
    }

    static func hasUnreadMessages(
        for context: ChatUnreadPeerContext,
        unreadPrivateMessages: Set<PeerID>
    ) -> Bool {
        guard !unreadPrivateMessages.isEmpty else {
            return false
        }

        if unreadPrivateMessages.contains(context.peerID) {
            return true
        }

        if let shortPeerID = shortAliasIfNoiseKey(context.peerID),
           unreadPrivateMessages.contains(shortPeerID) {
            return true
        }

        if let noiseKeyPeerID = context.noiseKeyPeerID {
            if unreadPrivateMessages.contains(noiseKeyPeerID) {
                return true
            }

            if let shortNoiseKeyPeerID = shortAliasIfNoiseKey(noiseKeyPeerID),
               unreadPrivateMessages.contains(shortNoiseKeyPeerID) {
                return true
            }
        }

        if let nostrPeerID = context.nostrPeerID,
           unreadPrivateMessages.contains(nostrPeerID) {
            return true
        }

        return false
    }
}
