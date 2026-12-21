import Foundation
import SwiftUI
import Testing
import BitFoundation
@testable import bitchat

/// `TextMessageView` is used with `.equatable()`, so its `==` decides when
/// SwiftUI skips a row. Each test changes one input of `==`.
@MainActor
struct TextMessageViewEqualityTests {
    private func makeMessage() -> BitchatMessage {
        BitchatMessage(
            id: "dm-equality-1",
            sender: "anon",
            content: "hello",
            timestamp: Date(timeIntervalSince1970: 10),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "builder",
            deliveryStatus: .sent
        )
    }

    @Test
    func sameMessageAndValuesCompareEqual() {
        let message = makeMessage()
        let reactions = [AggregatedReaction(emoji: "👍", count: 1, includesCurrentUser: false)]

        // Closures are not compared, so new closures still let SwiftUI skip the row.
        let first = TextMessageView(message: message, reactions: reactions, onToggleReaction: { _ in })
        let second = TextMessageView(message: message, reactions: reactions, onToggleReaction: { _ in })

        #expect(first == second)
    }

    @Test
    func statusChangedComparesDifferentAndDoesNotAliasEarlierRow() {
        var message = makeMessage()
        let before = TextMessageView(message: message)
        message.deliveryStatus = .read(by: "builder", at: Date(timeIntervalSince1970: 20))
        let after = TextMessageView(message: message)

        #expect(before.message.deliveryStatus == .sent)
        #expect(after.message.deliveryStatus == .read(by: "builder", at: Date(timeIntervalSince1970: 20)))
        #expect(before != after)
    }

    @Test
    func equalValuesCompareEqualAndChangedContentWithSameIDComparesDifferent() {
        let before = TextMessageView(message: makeMessage())
        let identical = TextMessageView(message: makeMessage())
        let edited = TextMessageView(
            message: BitchatMessage(
                id: "dm-equality-1",
                sender: "anon",
                content: "hello (edited)",
                timestamp: Date(timeIntervalSince1970: 10),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "builder",
                deliveryStatus: .sent
            )
        )

        #expect(before == identical)
        #expect(before != edited)
    }

    @Test
    func changedReactionsCompareDifferent() {
        let message = makeMessage()
        let before = TextMessageView(message: message)
        let after = TextMessageView(
            message: message,
            reactions: [AggregatedReaction(emoji: "👍", count: 1, includesCurrentUser: true)]
        )

        #expect(before != after)
    }

    @Test
    func changedHighlightComparesDifferent() {
        let message = makeMessage()
        let before = TextMessageView(message: message)
        let after = TextMessageView(message: message, isHighlighted: true)

        #expect(before != after)
    }

    @Test
    func changedGroupPositionComparesDifferent() {
        let message = makeMessage()
        let before = TextMessageView(message: message, groupPosition: .standalone)
        let after = TextMessageView(
            message: message,
            groupPosition: MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false)
        )

        #expect(before != after)
    }

    @Test
    func togglingReactionHandlerAvailabilityComparesDifferent() {
        let message = makeMessage()
        let reactions = [AggregatedReaction(emoji: "👍", count: 1, includesCurrentUser: false)]

        let enabled = TextMessageView(message: message, reactions: reactions, onToggleReaction: { _ in })
        let disabled = TextMessageView(message: message, reactions: reactions, onToggleReaction: nil)

        #expect(enabled != disabled)
    }

    @Test
    func splitModeSuppressesPublicComposerActionsWhileDMIsOpen() {
        let dmPeer = PeerID(str: "0102030405060708")

        #expect(MessageRowView.allowsComposerActions(privatePeer: nil, selectedPrivatePeerID: nil))
        #expect(!MessageRowView.allowsComposerActions(privatePeer: nil, selectedPrivatePeerID: dmPeer))
        #expect(MessageRowView.allowsComposerActions(privatePeer: dmPeer, selectedPrivatePeerID: dmPeer))
    }

    @Test
    func messageRowEqualityReflectsSplitComposerTargetAndBlockTarget() {
        let message = makeMessage()
        let dmPeer = PeerID(str: "0102030405060708")
        let geo = GeohashChannel(level: .city, geohash: "u4pruy")
        let makeRow = { (actionsTarget: Bool, blockTarget: ConversationTarget?) in
            MessageRowView(
                message: message,
                privatePeer: nil,
                reactions: [],
                isHighlighted: false,
                actionsTargetThisList: actionsTarget,
                conversationTarget: blockTarget,
                showSidebar: .constant(false),
                onInsertMention: { _ in },
                onReply: { _ in },
                onReact: { _ in },
                onTapQuote: { _, _ in }
            )
        }

        let active = makeRow(true, .publicChannel(.mesh))
        let suppressed = makeRow(false, .publicChannel(.mesh))
        let differentBlockTarget = makeRow(true, .privateChat(peerID: dmPeer, channel: .location(geo)))

        #expect(active != suppressed)
        #expect(active != differentBlockTarget)
    }
}
