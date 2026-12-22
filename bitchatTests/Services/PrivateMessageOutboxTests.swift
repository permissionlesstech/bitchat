import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct PrivateMessageOutboxTests {
    private let peer = PeerID(hexData: Data(repeating: 0x11, count: 32))

    private func message(_ id: String, at time: TimeInterval = 0) -> PrivateMessageOutbox.Message {
        .init(content: id, nickname: "test", messageID: id, timestamp: Date(timeIntervalSince1970: time))
    }

    @Test
    func equalTimestampsPreserveQueueOrderAndDeduplicateAliases() {
        let short = peer.toShort()
        let outbox = PrivateMessageOutbox([
            short: [message("early", at: -1), message("short")],
            peer: [message("z"), message("a")]
        ])
        let aliases = outbox.expandedAliases(for: [peer, short, peer])
        #expect(aliases == [peer, short])
        #expect(outbox.entries(for: aliases).map { $0.message.messageID } == ["early", "z", "a", "short"])
    }

    @Test
    func receiptDuringSendCannotRecreateMessageOrTouchOtherPeer() {
        let other = PeerID(hexData: Data(repeating: 0x22, count: 32))
        var outbox = PrivateMessageOutbox([peer: [message("same")], other: [message("same")]])
        let removed = outbox.remove("same", for: peer)
        let lateAttempt = outbox.recordAttempt("same", for: peer)
        let lateAcceptance = outbox.update("same", for: peer) { $0.bridgeAccepted = true }
        #expect(removed)
        #expect(!lateAttempt)
        #expect(!lateAcceptance)
        #expect(outbox.snapshot == [other: [message("same")]])
    }
}
