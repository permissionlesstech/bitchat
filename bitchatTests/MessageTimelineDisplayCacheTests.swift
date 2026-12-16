//
// MessageTimelineDisplayCacheTests.swift
// bitchatTests
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct MessageTimelineDisplayCacheTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let meID = PeerID(str: "aaaaaaaaaaaaaaaa")
    private let aliceID = PeerID(str: "1111111111111111")
    private let bobID = PeerID(str: "2222222222222222")

    private func makeMessage(
        id: String,
        sender: String = "alice",
        senderPeerID: PeerID? = nil,
        content: String? = nil,
        seconds: TimeInterval
    ) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: sender,
            content: content ?? "message-\(id)",
            timestamp: baseDate.addingTimeInterval(seconds),
            isRelay: false,
            senderPeerID: senderPeerID ?? (sender == "me" ? meID : aliceID)
        )
    }

    private func referenceItems(
        contextKey: String,
        messages: [BitchatMessage],
        renderedWindowCount: Int,
        consumedControlMessageIDs: Set<String>,
        isSelf: (BitchatMessage) -> Bool
    ) -> [MessageDisplayItem] {
        let slice = messages.suffix(max(0, renderedWindowCount))
        let filtered = slice.filter {
            $0.content.hasNonWhitespaceContent && !consumedControlMessageIDs.contains($0.id)
        }
        let positions = MessageGroupingPolicy.positions(for: filtered, isSelf: isSelf)
        return zip(filtered, positions).map { message, groupPosition in
            MessageDisplayItem(
                id: "\(contextKey)|\(message.id)",
                message: message,
                groupPosition: groupPosition
            )
        }
    }

    @Test
    func exactHitReusesItemsAcrossInPlaceDeliveryStatusUpdates() {
        let cache = MessageTimelineDisplayCache()
        let identity = MessageTimelineDisplayCache.SelfIdentity(meshPeerID: meID)
        let m1 = makeMessage(id: "m1", sender: "me", seconds: 10)
        let m2 = makeMessage(id: "m2", sender: "me", seconds: 20)
        let messages = [m1, m2]

        let first = cache.items(
            contextKey: "dm:\(aliceID)",
            messages: messages,
            renderedWindowCount: 50,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )

        m2.deliveryStatus = .delivered(to: "alice", at: baseDate)
        let second = cache.items(
            contextKey: "dm:\(aliceID)",
            messages: messages,
            renderedWindowCount: 50,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )

        #expect(first == second)
        #expect(first.count == 2)
        #expect(first[0].groupPosition == MessageGroupPosition(isFirstInGroup: true, isLastInGroup: false))
        #expect(first[1].groupPosition == MessageGroupPosition(isFirstInGroup: false, isLastInGroup: true))
    }

    @Test
    func incrementalTailAppendAndSlidingWindowMatchReference() {
        let cache = MessageTimelineDisplayCache()
        let identity = MessageTimelineDisplayCache.SelfIdentity(meshPeerID: meID)
        let isSelf: (BitchatMessage) -> Bool = { $0.senderPeerID == identity.meshPeerID }
        let contextKey = "mesh"

        // Start with a burst from alice, a whitespace-only entry, and bob.
        var messages: [BitchatMessage] = [
            makeMessage(id: "m0", sender: "alice", senderPeerID: aliceID, seconds: 10),
            makeMessage(id: "m1", sender: "alice", senderPeerID: aliceID, seconds: 20),
            makeMessage(id: "m2", sender: "alice", senderPeerID: aliceID, content: "   \n ", seconds: 25),
            makeMessage(id: "m3", sender: "alice", senderPeerID: aliceID, seconds: 30),
            makeMessage(id: "m4", sender: "bob", senderPeerID: bobID, seconds: 40)
        ]

        // Initial build with window smaller than total so m0 is outside window.
        let initial = cache.items(
            contextKey: contextKey,
            messages: messages,
            renderedWindowCount: 4,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: isSelf
        )
        #expect(initial == referenceItems(
            contextKey: contextKey,
            messages: messages,
            renderedWindowCount: 4,
            consumedControlMessageIDs: [],
            isSelf: isSelf
        ))

        // Append two alice-then-bob messages causing a 2-slot slide (dropping m1 and whitespace m2).
        messages.append(makeMessage(id: "m5", sender: "bob", senderPeerID: bobID, seconds: 50))
        messages.append(makeMessage(id: "m6", sender: "me", senderPeerID: meID, seconds: 60))

        let slid = cache.items(
            contextKey: contextKey,
            messages: messages,
            renderedWindowCount: 4,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: isSelf
        )
        #expect(slid == referenceItems(
            contextKey: contextKey,
            messages: messages,
            renderedWindowCount: 4,
            consumedControlMessageIDs: [],
            isSelf: isSelf
        ))
        // m3 was previously non-first (grouped after m1) and must become isFirstInGroup once m1 slides out.
        #expect(slid.first?.message.id == "m3")
        #expect(slid.first?.groupPosition == .standalone)

        // Append a consumed reaction control message at the tail (should be hidden, leaving bob group intact).
        let reaction = makeMessage(id: "r1", sender: "alice", senderPeerID: aliceID, content: "[react:m4:👍]", seconds: 65)
        messages.append(reaction)
        let consumed: Set<String> = [reaction.id]
        let withReaction = cache.items(
            contextKey: contextKey,
            messages: messages,
            renderedWindowCount: 4,
            consumedControlMessageIDs: consumed,
            selfIdentity: identity,
            isSelf: isSelf
        )
        #expect(withReaction == referenceItems(
            contextKey: contextKey,
            messages: messages,
            renderedWindowCount: 4,
            consumedControlMessageIDs: consumed,
            isSelf: isSelf
        ))
    }

    @Test
    func invalidatesOnMiddleReplacementIdentityChangeAndWindowShrink() {
        let cache = MessageTimelineDisplayCache()
        var identity = MessageTimelineDisplayCache.SelfIdentity(meshPeerID: meID)
        let m0 = makeMessage(id: "m0", sender: "alice", senderPeerID: aliceID, seconds: 10)
        let m1 = makeMessage(id: "m1", sender: "alice", senderPeerID: aliceID, seconds: 20)
        let m2 = makeMessage(id: "m2", sender: "alice", senderPeerID: aliceID, seconds: 30)
        var messages = [m0, m1, m2]

        _ = cache.items(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 10,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )

        // Middle upsert replaces m1 with a new BitchatMessage instance (e.g. rewritten senderPeerID).
        let replacedM1 = m1.withSenderPeerID(meID)
        messages[1] = replacedM1
        let afterUpsert = cache.items(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 10,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )
        #expect(afterUpsert == referenceItems(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 10,
            consumedControlMessageIDs: [],
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        ))
        #expect(afterUpsert[1].message === replacedM1)

        // Self identity change (e.g. panic wipe or geochat identity change) invalidates cache.
        identity = MessageTimelineDisplayCache.SelfIdentity(meshPeerID: bobID)
        let afterIdentityChange = cache.items(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 10,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )
        #expect(afterIdentityChange == referenceItems(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 10,
            consumedControlMessageIDs: [],
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        ))

        // Shrinking window to 0 then back to 2 works cleanly.
        let emptyWindow = cache.items(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 0,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )
        #expect(emptyWindow.isEmpty)

        let shrunk = cache.items(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 2,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        )
        #expect(shrunk == referenceItems(
            contextKey: "geo:u4pruy",
            messages: messages,
            renderedWindowCount: 2,
            consumedControlMessageIDs: [],
            isSelf: { $0.senderPeerID == identity.meshPeerID }
        ))
    }
}
