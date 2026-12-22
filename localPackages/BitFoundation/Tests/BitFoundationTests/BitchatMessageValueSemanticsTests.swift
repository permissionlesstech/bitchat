//
// BitchatMessageValueSemanticsTests.swift
// BitFoundationTests
//
// Verifies that BitchatMessage behaves as a pure Sendable value type:
// copying and mutating deliveryStatus never aliases the original value,
// Equatable compares all semantic fields, and instances cross concurrency
// boundaries without unchecked Sendable workarounds.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import BitFoundation

struct BitchatMessageValueSemanticsTests {
    private static func assertSendable<T: Sendable>(_ value: T) -> T {
        value
    }

    @Test
    func mutatingCopiedDeliveryStatusDoesNotMutateOriginal() {
        let original = BitchatMessage(
            id: "msg-value-1",
            sender: "alice",
            content: "hello mesh",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "bob",
            senderPeerID: PeerID(str: "0102030405060708"),
            deliveryStatus: .sending
        )

        var mutatedCopy = original
        mutatedCopy.deliveryStatus = .sent

        let readCopy = original.withDeliveryStatus(.read(by: "bob", at: Date(timeIntervalSince1970: 1_700_000_010)))

        #expect(original.deliveryStatus == .sending)
        #expect(mutatedCopy.deliveryStatus == .sent)
        #expect(readCopy.deliveryStatus == .read(by: "bob", at: Date(timeIntervalSince1970: 1_700_000_010)))
        #expect(original != mutatedCopy)
        #expect(original != readCopy)
        #expect(mutatedCopy != readCopy)
    }

    @Test
    func sendableAndIdentifiableAndFullFieldEquality() async {
        let timestamp = Date(timeIntervalSince1970: 1_700_000_100)
        let message = Self.assertSendable(
            BitchatMessage(
                id: "msg-sendable-1",
                sender: "alice",
                content: "hi",
                timestamp: timestamp,
                isRelay: false,
                isPrivate: true,
                recipientNickname: "bob",
                senderPeerID: PeerID(str: "abcdef1234567890"),
                mentions: ["bob"],
                deliveryStatus: .sent,
                isBridged: true
            )
        )

        #expect(message.id == "msg-sendable-1")

        let echoed = await Task.detached { () -> BitchatMessage in
            message.withDeliveryStatus(.delivered(to: "bob", at: timestamp.addingTimeInterval(5)))
        }.value

        #expect(message.deliveryStatus == .sent)
        #expect(echoed.deliveryStatus == .delivered(to: "bob", at: timestamp.addingTimeInterval(5)))
        #expect(echoed.id == message.id)
        #expect(echoed != message)

        let unbridged = BitchatMessage(
            id: message.id,
            sender: message.sender,
            content: message.content,
            timestamp: message.timestamp,
            isRelay: message.isRelay,
            isPrivate: message.isPrivate,
            recipientNickname: message.recipientNickname,
            senderPeerID: message.senderPeerID,
            mentions: message.mentions,
            deliveryStatus: message.deliveryStatus,
            isBridged: false
        )
        #expect(unbridged != message)
    }
}
