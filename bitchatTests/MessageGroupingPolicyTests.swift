//
// MessageGroupingPolicyTests.swift
// bitchatTests
//

import BitFoundation
import Foundation
import XCTest
@testable import bitchat

final class MessageGroupingPolicyTests: XCTestCase {
    private func makeMessage(
        id: String,
        sender: String,
        senderPeerID: PeerID? = nil,
        seconds: TimeInterval,
        isBridged: Bool = false
    ) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: sender,
            content: "msg-\(id)",
            timestamp: Date(timeIntervalSince1970: seconds),
            isRelay: false,
            senderPeerID: senderPeerID,
            isBridged: isBridged
        )
    }

    func test_equivalentUnicodeNicknamesStayInOneBurst() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "caf\u{00E9}", senderPeerID: aliceID, seconds: 100),
            makeMessage(id: "2", sender: "cafe\u{0301}", senderPeerID: aliceID, seconds: 110)
        ]
        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })
        XCTAssertFalse(positions[1].isFirstInGroup)
        XCTAssertTrue(positions[0].isLastInGroup == false)
    }

    func test_consecutiveSameSenderWithinIntervalGroupsBurst() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 100),
            makeMessage(id: "2", sender: "alice", senderPeerID: aliceID, seconds: 140),
            makeMessage(id: "3", sender: "alice", senderPeerID: aliceID, seconds: 220)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [
            MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            MessageGroupPosition(isFirstInGroup: false, isLastInGroup: false),
            MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true)
        ])
    }

    func test_gapExceedingMaxIntervalStartsNewGroup() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 100),
            makeMessage(id: "2", sender: "alice", senderPeerID: aliceID, seconds: 221)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [.standalone, .standalone])
    }

    func test_negativeTimestampDeltaBreaksGroup() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 200),
            makeMessage(id: "2", sender: "alice", senderPeerID: aliceID, seconds: 190)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [.standalone, .standalone])
    }

    func test_sameNicknameDifferentPeerIDDoesNotGroup() {
        let alice1 = PeerID(str: "1111111111111111")
        let alice2 = PeerID(str: "2222222222222222")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: alice1, seconds: 100),
            makeMessage(id: "2", sender: "alice", senderPeerID: alice2, seconds: 110)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [.standalone, .standalone])
    }

    func test_samePeerRenamedBreaksGroup() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 100),
            makeMessage(id: "2", sender: "alicia", senderPeerID: aliceID, seconds: 110)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [.standalone, .standalone])
    }

    func test_selfMessagesGroupEvenAcrossNicknameChange() {
        let meID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let messages = [
            makeMessage(id: "1", sender: "oldnick", senderPeerID: meID, seconds: 100),
            makeMessage(id: "2", sender: "newnick", senderPeerID: meID, seconds: 120)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { $0.senderPeerID == meID })

        XCTAssertEqual(positions, [
            MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true)
        ])
    }

    func test_systemMessagesAlwaysStandAloneAndBreakSurroundingGroup() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 100),
            makeMessage(id: "2", sender: "system", seconds: 105),
            makeMessage(id: "3", sender: "alice", senderPeerID: aliceID, seconds: 110)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [.standalone, .standalone, .standalone])
    }

    func test_bridgedAndArchivedChangesBreakGroup() {
        let aliceID = PeerID(str: "1111111111111111")
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 100, isBridged: false),
            makeMessage(id: "2", sender: "alice", senderPeerID: aliceID, seconds: 110, isBridged: true),
            makeMessage(
                id: "\(BitchatMessage.archivedEchoIDPrefix)3",
                sender: "alice",
                senderPeerID: aliceID,
                seconds: 120,
                isBridged: true
            )
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [.standalone, .standalone, .standalone])
    }

    func test_forcesVisibleDeliveryStatusForActionableStatesOnly() {
        XCTAssertTrue(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.sending))
        XCTAssertTrue(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.partiallyDelivered(reached: 1, total: 3)))
        XCTAssertTrue(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.failed(reason: "Offline")))
        XCTAssertTrue(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.carried))

        XCTAssertFalse(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.notSentYet))
        XCTAssertFalse(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.sent))
        XCTAssertFalse(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.delivered(to: "bob", at: Date())))
        XCTAssertFalse(MessageGroupingPolicy.forcesVisibleDeliveryStatus(.read(by: "bob", at: Date())))
    }

    func test_metadataVisibilityIncomingPublicShowsHeaderOnFirstAndNeverFooter() {
        let first = MessageGroupingPolicy.metadataVisibility(
            isSelf: false,
            isOneToOneDM: false,
            isBridged: true,
            groupPosition: MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            deliveryStatus: .notSentYet,
            showsDeliveryStatus: false
        )
        XCTAssertTrue(first.showsHeader)
        XCTAssertFalse(first.showsFooterRow)

        let last = MessageGroupingPolicy.metadataVisibility(
            isSelf: false,
            isOneToOneDM: false,
            isBridged: true,
            groupPosition: MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true),
            deliveryStatus: .notSentYet,
            showsDeliveryStatus: false
        )
        XCTAssertFalse(last.showsHeader)
        XCTAssertFalse(last.showsFooterRow)
    }

    func test_metadataVisibilityIncomingDMShowsFooterOnLastOnly() {
        let first = MessageGroupingPolicy.metadataVisibility(
            isSelf: false,
            isOneToOneDM: true,
            isBridged: true,
            groupPosition: MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            deliveryStatus: .notSentYet,
            showsDeliveryStatus: false
        )
        XCTAssertFalse(first.showsHeader)
        XCTAssertFalse(first.showsFooterRow)

        let last = MessageGroupingPolicy.metadataVisibility(
            isSelf: false,
            isOneToOneDM: true,
            isBridged: true,
            groupPosition: MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true),
            deliveryStatus: .notSentYet,
            showsDeliveryStatus: false
        )
        XCTAssertFalse(last.showsHeader)
        XCTAssertTrue(last.showsFooterBridgedBadge)
        XCTAssertTrue(last.showsFooterTimestamp)
        XCTAssertFalse(last.showsFooterDeliveryStatus)
    }

    func test_metadataVisibilitySelfKeepsActionableDeliveryStatusMidBurst() {
        let middleSent = MessageGroupingPolicy.metadataVisibility(
            isSelf: true,
            isOneToOneDM: true,
            isBridged: false,
            groupPosition: MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            deliveryStatus: .sent,
            showsDeliveryStatus: true
        )
        XCTAssertFalse(middleSent.showsHeader)
        XCTAssertFalse(middleSent.showsFooterRow)

        let middleFailed = MessageGroupingPolicy.metadataVisibility(
            isSelf: true,
            isOneToOneDM: true,
            isBridged: false,
            groupPosition: MessageGroupPosition(isFirstInGroup: false, isLastInGroup: false),
            deliveryStatus: .failed(reason: "Offline"),
            showsDeliveryStatus: true
        )
        XCTAssertFalse(middleFailed.showsFooterTimestamp)
        XCTAssertTrue(middleFailed.showsFooterDeliveryStatus)
        XCTAssertTrue(middleFailed.showsFooterRow)

        let lastDelivered = MessageGroupingPolicy.metadataVisibility(
            isSelf: true,
            isOneToOneDM: true,
            isBridged: false,
            groupPosition: MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true),
            deliveryStatus: .delivered(to: "bob", at: Date()),
            showsDeliveryStatus: true
        )
        XCTAssertTrue(lastDelivered.showsFooterTimestamp)
        XCTAssertTrue(lastDelivered.showsFooterDeliveryStatus)
    }
}
