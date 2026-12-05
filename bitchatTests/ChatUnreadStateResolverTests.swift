import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct ChatUnreadStateResolverTests {
    @Test
    func directUnreadPeerReturnsTrue() {
        let peerID = PeerID(str: "peer-a")
        let context = ChatUnreadPeerContext(
            peerID: peerID,
            noiseKeyPeerID: nil,
            nostrPeerID: nil
        )

        #expect(ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: [peerID]
        ))
    }

    @Test
    func stableNoiseKeyUnreadReturnsTrue() {
        let peerID = PeerID(str: "ephemeral")
        let stableID = PeerID(str: "stable")
        let context = ChatUnreadPeerContext(
            peerID: peerID,
            noiseKeyPeerID: stableID,
            nostrPeerID: nil
        )

        #expect(ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: [stableID]
        ))
    }

    @Test
    func nostrConversationUnreadReturnsTrue() {
        let peerID = PeerID(str: "ephemeral")
        let nostrID = PeerID(nostr_: "abcdef")
        let context = ChatUnreadPeerContext(
            peerID: peerID,
            noiseKeyPeerID: nil,
            nostrPeerID: nostrID
        )

        #expect(ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: [nostrID]
        ))
    }

    @Test
    func shortPeerIDUnreadWhenContextUsesFullNoiseKeyReturnsTrue() {
        let noiseKey = Data((0..<32).map(UInt8.init))
        let stableID = PeerID(hexData: noiseKey)
        let shortID = stableID.toShort()
        let context = ChatUnreadPeerContext(
            peerID: stableID,
            noiseKeyPeerID: nil,
            nostrPeerID: nil
        )

        #expect(ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: [shortID]
        ))
    }

    @Test
    func shortNoiseKeyPeerIDUnreadWhenContextUsesDifferentPeerIDReturnsTrue() {
        let noiseKey = Data((32..<64).map(UInt8.init))
        let stableID = PeerID(hexData: noiseKey)
        let shortID = stableID.toShort()
        let context = ChatUnreadPeerContext(
            peerID: PeerID(str: "ephemeral"),
            noiseKeyPeerID: stableID,
            nostrPeerID: nil
        )

        #expect(ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: [shortID]
        ))
    }

    @Test
    func emptyUnreadSetReturnsFalse() {
        let noiseKey = Data((0..<32).map(UInt8.init))
        let context = ChatUnreadPeerContext(
            peerID: PeerID(hexData: noiseKey),
            noiseKeyPeerID: nil,
            nostrPeerID: nil
        )

        #expect(!ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: []
        ))
    }

    @Test
    func nonNoisePrefixOrNonHexPeerIDDoesNotMatchShortAlias() {
        let noiseKey = Data((0..<32).map(UInt8.init))
        let stableID = PeerID(hexData: noiseKey)
        let shortID = stableID.toShort()
        let prefixedFakeID = PeerID(str: "nostr_\(stableID.id)")
        let zeroXFakeID = PeerID(str: "0x" + String(stableID.id.dropFirst(2)))

        #expect(!ChatUnreadStateResolver.hasUnreadMessages(
            for: ChatUnreadPeerContext(peerID: prefixedFakeID, noiseKeyPeerID: nil, nostrPeerID: nil),
            unreadPrivateMessages: [shortID]
        ))
        #expect(!ChatUnreadStateResolver.hasUnreadMessages(
            for: ChatUnreadPeerContext(peerID: zeroXFakeID, noiseKeyPeerID: nil, nostrPeerID: nil),
            unreadPrivateMessages: [shortID]
        ))
    }

    @Test
    func unrelatedUnreadConversationReturnsFalse() {
        let peerID = PeerID(str: "mesh-peer")
        let geoDM = PeerID(nostr_: "0123456789abcdef")
        let context = ChatUnreadPeerContext(
            peerID: peerID,
            noiseKeyPeerID: nil,
            nostrPeerID: nil
        )

        #expect(!ChatUnreadStateResolver.hasUnreadMessages(
            for: context,
            unreadPrivateMessages: [geoDM]
        ))
    }
}
