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
        isBridged: Bool = false,
        isSystemNotice: Bool = false
    ) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: sender,
            content: "msg-\(id)",
            timestamp: Date(timeIntervalSince1970: seconds),
            isRelay: false,
            senderPeerID: senderPeerID,
            isBridged: isBridged,
            isSystemNotice: isSystemNotice
        )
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
            makeMessage(id: "2", sender: "system", seconds: 105, isSystemNotice: true),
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

    func test_hiddenMetadataAccessibilityLabelNamesWhatTheRowHides() {
        func label(isSelf: Bool, isOneToOneDM: Bool, first: Bool, last: Bool) -> String? {
            MessageGroupingPolicy.hiddenMetadataAccessibilityLabel(
                sender: "alice#1a2b",
                timestamp: "14:03:12",
                isSelf: isSelf,
                isOneToOneDM: isOneToOneDM,
                groupPosition: MessageGroupPosition(isFirstInGroup: first, isLastInGroup: last)
            )
        }

        // Incoming public/group: the header (sender + time) shows on the first row only.
        XCTAssertNil(label(isSelf: false, isOneToOneDM: false, first: true, last: false))
        XCTAssertEqual(label(isSelf: false, isOneToOneDM: false, first: false, last: false), "alice#1a2b, 14:03:12")
        XCTAssertEqual(label(isSelf: false, isOneToOneDM: false, first: false, last: true), "alice#1a2b, 14:03:12")
        // Self and incoming 1:1 DM: the footer time shows on the last row only; no sender.
        XCTAssertEqual(label(isSelf: true, isOneToOneDM: false, first: true, last: false), "14:03:12")
        XCTAssertNil(label(isSelf: true, isOneToOneDM: false, first: false, last: true))
        XCTAssertEqual(label(isSelf: false, isOneToOneDM: true, first: false, last: false), "14:03:12")
        XCTAssertNil(label(isSelf: false, isOneToOneDM: true, first: false, last: true))
        // A standalone row shows everything.
        XCTAssertNil(label(isSelf: false, isOneToOneDM: false, first: true, last: true))
        XCTAssertNil(label(isSelf: true, isOneToOneDM: true, first: true, last: true))
    }

    func test_hiddenMetadataAccessibilityLabelMatchesMetadataVisibility() {
        for isSelf in [false, true] {
            for isOneToOneDM in [false, true] {
                for first in [false, true] {
                    for last in [false, true] {
                        let position = MessageGroupPosition(isFirstInGroup: first, isLastInGroup: last)
                        let visibility = MessageGroupingPolicy.metadataVisibility(
                            isSelf: isSelf,
                            isOneToOneDM: isOneToOneDM,
                            isBridged: false,
                            groupPosition: position,
                            deliveryStatus: .sent,
                            showsDeliveryStatus: false
                        )
                        let label = MessageGroupingPolicy.hiddenMetadataAccessibilityLabel(
                            sender: "alice#1a2b",
                            timestamp: "14:03:12",
                            isSelf: isSelf,
                            isOneToOneDM: isOneToOneDM,
                            groupPosition: position
                        )
                        let context = "isSelf=\(isSelf) dm=\(isOneToOneDM) first=\(first) last=\(last)"
                        let showsTime = visibility.showsHeader || visibility.showsFooterTimestamp
                        XCTAssertEqual(label == nil, showsTime, context)
                        let hidesSender = !isSelf && !isOneToOneDM && !visibility.showsHeader
                        XCTAssertEqual(label?.hasPrefix("alice#1a2b") ?? false, hidesSender, context)
                    }
                }
            }
        }
    }
}
