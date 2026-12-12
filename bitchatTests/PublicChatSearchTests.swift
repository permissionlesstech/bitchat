//
// PublicChatSearchTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct PublicChatSearchTests {
    private func message(_ number: Int, text: String = "meetup") -> BitchatMessage {
        BitchatMessage(
            id: "m\(number)",
            sender: "alice",
            content: text,
            timestamp: Date(timeIntervalSince1970: TimeInterval(number)),
            isRelay: false
        )
    }

    @Test func incomingMessagesPreserveThePendingJumpAndThenTheSelectedMatch() async throws {
        let store = ConversationStore()
        let timeline = PublicChatModel(conversations: store)
        store.appendBatch([message(1), message(2, text: "unrelated")], to: .mesh)

        let search = PublicChatSearch()
        search.open()
        search.query = " MEETUP "
        search.scheduleRefresh(in: timeline, queryChanged: true)
        let first = try #require(search.pendingRefresh)
        store.append(message(3), to: .mesh)
        for _ in 0..<32 {
            search.scheduleRefresh(in: timeline, queryChanged: false)
        }
        #expect(search.pendingRefresh == first)
        #expect(!first.isCancelled)
        await first.value

        #expect(search.matchCount == 2)
        #expect(search.activeMessageID == "m3")
        #expect(search.jumpRequestID == 1)
        search.previous()
        #expect(search.activeMessageID == "m1")

        // Replayed history shifts the index of the selected message.
        store.appendBatch([message(0), message(4)], to: .mesh)
        search.scheduleRefresh(in: timeline, queryChanged: false)
        await search.pendingRefresh?.value
        #expect(search.activeMessageID == "m1")
        #expect(search.activeIndex == 1)
        #expect(search.jumpRequestID == 2)
    }

    @Test func changedQueryReplacesPendingJump() async throws {
        let store = ConversationStore()
        let timeline = PublicChatModel(conversations: store)
        store.appendBatch([message(1), message(2, text: "lunch")], to: .mesh)
        let search = PublicChatSearch()
        search.open()
        search.query = "meetup"
        search.scheduleRefresh(in: timeline, queryChanged: true)
        let first = try #require(search.pendingRefresh)
        search.query = "lunch"
        search.scheduleRefresh(in: timeline, queryChanged: true)
        await search.pendingRefresh?.value
        #expect(first.isCancelled)
        #expect(search.activeMessageID == "m2")
        #expect(search.jumpRequestID == 1)
    }

    @Test func navigationWrapsAndEmptyQueriesClearTheHighlight() async {
        let store = ConversationStore()
        let timeline = PublicChatModel(conversations: store)
        store.appendBatch([message(1), message(2)], to: .mesh)
        let search = PublicChatSearch()
        search.open()
        search.query = "meetup"
        search.scheduleRefresh(in: timeline, queryChanged: true)
        await search.pendingRefresh?.value

        search.next()
        #expect(search.activeMessageID == "m1")
        search.previous()
        #expect(search.activeMessageID == "m2")
        #expect(search.jumpRequestID == 3)

        search.query = " \n"
        search.scheduleRefresh(in: timeline, queryChanged: true)
        #expect(search.isPresented)
        #expect(search.matchCount == 0)
        #expect(search.activeMessageID == nil)
        #expect(search.pendingRefresh == nil)
        search.next()
        #expect(search.jumpRequestID == 3)
    }

    @Test func closingOneWindowSearchCancelsOnlyItsPendingJump() async throws {
        let store = ConversationStore()
        let timeline = PublicChatModel(conversations: store)
        store.append(message(1), to: .mesh)
        let first = PublicChatSearch()
        let second = PublicChatSearch()
        for search in [first, second] {
            search.open()
            search.query = "meetup"
            search.scheduleRefresh(in: timeline, queryChanged: true)
        }
        let cancelled = try #require(first.pendingRefresh)
        first.close()
        await cancelled.value
        await second.pendingRefresh?.value

        #expect(cancelled.isCancelled)
        #expect(!first.isPresented)
        #expect(first.query.isEmpty)
        #expect(first.activeMessageID == nil)
        #expect(first.jumpRequestID == 0)
        #expect(second.isPresented)
        #expect(second.activeMessageID == "m1")
        #expect(second.jumpRequestID == 1)
    }

    @Test func deinitCancelsPendingRefresh() async throws {
        let store = ConversationStore()
        let timeline = PublicChatModel(conversations: store)
        store.append(message(1), to: .mesh)
        var search: PublicChatSearch? = PublicChatSearch()
        search?.open()
        search?.query = "meetup"
        search?.scheduleRefresh(in: timeline, queryChanged: true)
        let pending = try #require(search?.pendingRefresh)
        search = nil
        #expect(pending.isCancelled)
        await pending.value
    }
}
