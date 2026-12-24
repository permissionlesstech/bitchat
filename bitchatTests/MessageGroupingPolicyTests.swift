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

    func test_burstEndsOnceItSpansMoreThanMaxInterval() {
        let aliceID = PeerID(str: "1111111111111111")
        // Every gap is under 120 s, but 338 s is 238 s after the burst's first message.
        let messages = [
            makeMessage(id: "1", sender: "alice", senderPeerID: aliceID, seconds: 100),
            makeMessage(id: "2", sender: "alice", senderPeerID: aliceID, seconds: 219),
            makeMessage(id: "3", sender: "alice", senderPeerID: aliceID, seconds: 338),
            makeMessage(id: "4", sender: "alice", senderPeerID: aliceID, seconds: 400)
        ]

        let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in false })

        XCTAssertEqual(positions, [
            MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true),
            MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false),
            MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true)
        ])
    }

    func test_eachRowIsWithinMaxIntervalOfTheTimesItsBurstShows() {
        let aliceID = PeerID(str: "1111111111111111")
        // A steady chain of 100 s gaps over 900 s.
        let messages = (0..<10).map { index in
            makeMessage(id: "\(index)", sender: "alice", senderPeerID: aliceID, seconds: 100 + Double(index) * 100)
        }

        // Incoming rows show the first row's time; self and 1:1 DM rows show the last row's.
        for isSelf in [false, true] {
            let positions = MessageGroupingPolicy.positions(for: messages, isSelf: { _ in isSelf })
            var bursts: [[Int]] = []
            for (index, position) in positions.enumerated() {
                if position.isFirstInGroup { bursts.append([]) }
                bursts[bursts.count - 1].append(index)
            }

            XCTAssertEqual(bursts.count, 5, "isSelf=\(isSelf)")
            for burst in bursts {
                let first = messages[burst.first!].timestamp
                let last = messages[burst.last!].timestamp
                XCTAssertTrue(positions[burst.last!].isLastInGroup)
                XCTAssertLessThanOrEqual(
                    last.timeIntervalSince(first),
                    MessageGroupingPolicy.groupIntervalSeconds,
                    "isSelf=\(isSelf) burst=\(burst)"
                )
            }
        }
    }

    func test_slidingRenderWindowDoesNotReanchorInteriorBursts() {
        let alice = PeerID(str: "1111111111111111")
        let local = PeerID(str: "2222222222222222")
        let messages = (0...150).map {
            makeMessage(id: String($0), sender: "alice", senderPeerID: alice, seconds: Double($0 * 100))
        }
        let cache = MessageGroupingPolicy.TimelineCache()
        cache.update(context: "mesh", revision: 1, messages: Array(messages.dropLast()), consumedMessageIDs: [], meshPeerID: local, geoPeerID: nil)
        let before = messages.dropFirst(2).dropLast().map { cache.position(for: $0.id, isFirstVisible: false) }
        cache.update(context: "mesh", revision: 2, messages: messages, consumedMessageIDs: [], meshPeerID: local, geoPeerID: nil)
        let after = messages.dropFirst(2).dropLast().map { cache.position(for: $0.id, isFirstVisible: false) }
        XCTAssertEqual(before, after)
        XCTAssertEqual(cache.position(for: "1", isFirstVisible: true), .standalone)
        XCTAssertEqual(cache.position(for: "2", isFirstVisible: false), .init(isFirstInGroup: true, isLastInGroup: false))

        // Also simulate the underlying retained timeline evicting its oldest
        // row at capacity rather than only sliding the render window.
        cache.update(context: "mesh", revision: 3, messages: Array(messages.dropFirst()), consumedMessageIDs: [], meshPeerID: local, geoPeerID: nil)
        let afterEviction = messages.dropFirst(2).dropLast().map { cache.position(for: $0.id, isFirstVisible: false) }
        XCTAssertEqual(before, afterEviction)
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
