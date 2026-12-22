//
// MessageListScrollPolicyTests.swift
// bitchatTests
//
// The pure rules behind MessageListView's scroll position: appended-message
// counting (including at the store cap, where the count stops moving), the
// window size that keeps a scrolled-up reader's first row in place, the
// reaction to a timeline change (land, follow, keep position, hold), which
// row callbacks count, and the gates on expansion and follow-scrolls.
//

import BitFoundation
import Foundation
import SwiftUI
import Testing
@testable import bitchat

private typealias Policy = MessageListScrollPolicy

private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

private func message(_ index: Int, sender: String = "alice", content: String? = nil, at timestamp: Double? = nil) -> BitchatMessage {
    BitchatMessage(
        id: "m\(index)",
        sender: sender,
        content: content ?? "message \(index)",
        timestamp: baseDate.addingTimeInterval(timestamp ?? Double(index)),
        isRelay: false
    )
}

private func timeline(_ range: Range<Int>) -> [BitchatMessage] {
    range.map { message($0) }
}

/// Inserts a late message (older timestamp) just before `index`.
private func inserting(_ late: BitchatMessage, before index: Int, in messages: [BitchatMessage]) -> [BitchatMessage] {
    var copy = messages
    copy.insert(late, at: index)
    return copy
}

struct MessageListScrollPolicyTests {

    // MARK: - Timeline marks

    @Test
    func timelineMark_recordsTheNewestMessageAndTheWindowsFirstRow() {
        let messages = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 4)

        #expect(mark.newestMessageID == "m9")
        #expect(mark.newestTimestamp == messages[9].timestamp)
        #expect(mark.windowFirstMessageID == "m6")
        #expect(mark.windowCount == 4)

        // A window wider than the timeline starts at its oldest message.
        #expect(Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 300).windowFirstMessageID == "m0")
        // An empty timeline marks nothing.
        let empty = Policy.TimelineMark(contextKey: "mesh", messages: [], windowCount: 300)
        #expect(empty.newestMessageID == nil)
        #expect(empty.windowFirstMessageID == nil)
    }

    @Test
    func timelineMark_withWindowCountRetakesOnlyTheWindow() {
        let messages = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "geo:u4pruy", messages: Array(messages.prefix(8)), windowCount: 4)

        let expanded = mark.withWindowCount(7, in: messages)

        #expect(expanded.contextKey == "geo:u4pruy")
        // What was seen stays as it was; the window is re-taken.
        #expect(expanded.newestMessageID == "m7")
        #expect(expanded.windowFirstMessageID == "m3")
        #expect(expanded.windowCount == 7)
    }

    // MARK: - Appended messages

    @Test
    func appended_countsOnlyMessagesAfterTheMarkedNewest() {
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: timeline(0..<6), windowCount: 300)
        var messages = timeline(0..<9)
        messages.append(message(9, sender: "system"))
        messages.append(message(10, content: "   "))

        let appended = Policy.appended(since: mark, in: messages)

        // m6, m7, m8, a system line and a whitespace-only message landed; the
        // pill counts only the three human messages.
        #expect(appended == Policy.Appended(total: 5, rendered: 4, unseen: 3))
    }

    @Test
    func appended_countsEverythingWhenTheTimelineWasEmpty() {
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: [], windowCount: 300)

        #expect(Policy.appended(since: mark, in: timeline(0..<3)) == Policy.Appended(total: 3, rendered: 3, unseen: 3))
        #expect(Policy.appended(since: mark, in: []) == Policy.Appended())
    }

    @Test
    func appended_keepsCountingAtTheStoreCap() {
        // At the cap every append evicts the oldest message: the count never
        // moves, but the appended messages are still found after the newest.
        let capped = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: capped, windowCount: 300)
        let afterThreeAppends = timeline(3..<13)
        #expect(afterThreeAppends.count == capped.count)

        #expect(Policy.appended(since: mark, in: afterThreeAppends) == Policy.Appended(total: 3, rendered: 3, unseen: 3))
    }

    @Test
    func appended_doesNotCountLateMessagesLandingAboveTheNewest() {
        let messages = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 300)
        let late = message(100, at: 7.5)

        let withLate = inserting(late, before: 8, in: messages)

        #expect(Policy.appended(since: mark, in: withLate) == Policy.Appended())
    }

    @Test
    func appended_fallsBackToTimestampsWhenTheNewestIsGone() {
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: timeline(0..<10), windowCount: 300)

        // The newest seen message was removed (e.g. a block purge); two
        // newer ones landed since.
        let removedNewest = timeline(0..<9) + timeline(10..<12)
        #expect(Policy.appended(since: mark, in: removedNewest) == Policy.Appended(total: 2, rendered: 2, unseen: 2))

        // A burst larger than the cap evicted it: everything left is newer.
        let evictedNewest = timeline(20..<30)
        #expect(Policy.appended(since: mark, in: evictedNewest) == Policy.Appended(total: 10, rendered: 10, unseen: 10))
    }

    // MARK: - Window growth

    @Test
    func windowCountKeepingFirstRow_growsOverMessagesAppendedBelowIt() {
        let messages = timeline(0..<20)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 10)

        let grown = Policy.windowCountKeepingFirstRow(
            current: 10,
            mark: mark,
            appendedCount: 0,
            in: messages + timeline(20..<23)
        )

        #expect(grown == 13)
        #expect((messages + timeline(20..<23)).suffix(grown).first?.id == "m10")
    }

    @Test
    func windowCountKeepingFirstRow_absorbsLateMessagesInsertedBelowIt() {
        let messages = timeline(0..<20)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 10)

        // Below the first row: the window grows to keep it.
        let lateInside = inserting(message(100, at: 15.5), before: 16, in: messages)
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: mark, appendedCount: 0, in: lateInside) == 11)

        // Above the first row: the suffix already keeps it.
        let lateAbove = inserting(message(101, at: 4.5), before: 5, in: messages)
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: mark, appendedCount: 0, in: lateAbove) == 10)
    }

    @Test
    func windowCountKeepingFirstRow_keepsTheFirstRowAtTheStoreCap() {
        let capped = timeline(0..<20)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: capped, windowCount: 10)
        // Two appends, two head evictions: same count, first row two places up.
        let afterTwoAppends = timeline(2..<22)

        let grown = Policy.windowCountKeepingFirstRow(current: 10, mark: mark, appendedCount: 2, in: afterTwoAppends)

        #expect(grown == 12)
        #expect(afterTwoAppends.suffix(grown).first?.id == "m10")
    }

    @Test
    func windowCountKeepingFirstRow_growsByTheAppendedCountWithoutAUsableMark() {
        let messages = timeline(0..<30)

        // No mark (fresh context): grow by what was appended.
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: nil, appendedCount: 3, in: messages) == 13)

        // A mark taken at another window size (the window was expanded since).
        let stale = Policy.TimelineMark(contextKey: "mesh", messages: timeline(0..<27), windowCount: 8)
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: stale, appendedCount: 3, in: messages) == 13)

        // The first row itself is gone (removed or evicted).
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: timeline(0..<27), windowCount: 10)
        let withoutFirstRow = messages.filter { $0.id != "m17" }
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: mark, appendedCount: 3, in: withoutFirstRow) == 13)

        // Nothing appended and nothing to hold: the window stays.
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: nil, appendedCount: 0, in: messages) == 10)
    }

    @Test
    func windowCountKeepingFirstRow_neverShrinksNorOutgrowsTheTimeline() {
        // A timeline shorter than the window keeps the window size.
        let short = timeline(0..<5)
        let shortMark = Policy.TimelineMark(contextKey: "mesh", messages: short, windowCount: 300)
        #expect(Policy.windowCountKeepingFirstRow(current: 300, mark: shortMark, appendedCount: 2, in: short + timeline(5..<7)) == 300)

        // Growth stops at the timeline's length.
        let messages = timeline(0..<12)
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: nil, appendedCount: 50, in: messages) == 12)

        // Removals below the first row never shrink the window.
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 10)
        let removedBelow = messages.filter { $0.id != "m9" && $0.id != "m10" }
        #expect(Policy.windowCountKeepingFirstRow(current: 10, mark: mark, appendedCount: 0, in: removedBelow) == 10)
    }

    // MARK: - Gates

    @Test
    func canExpandWindow_waitsForTheRestoreAndForTheBottomOfThisContext() {
        #expect(Policy.canExpandWindow(isRestoringExpansion: false, bottomSettledContextKey: "mesh", contextKey: "mesh"))
        // A previous expansion's position restore is still queued.
        #expect(!Policy.canExpandWindow(isRestoringExpansion: true, bottomSettledContextKey: "mesh", contextKey: "mesh"))
        // The initial scroll to the bottom has not landed yet.
        #expect(!Policy.canExpandWindow(isRestoringExpansion: false, bottomSettledContextKey: nil, contextKey: "mesh"))
        // It landed in another conversation.
        #expect(!Policy.canExpandWindow(isRestoringExpansion: false, bottomSettledContextKey: "geo:u4pruy", contextKey: "mesh"))
    }

    @Test
    func shouldRunDeferredFollowScroll_requiresTheBottomOfTheSameTimeline() {
        #expect(Policy.shouldRunDeferredFollowScroll(isAtBottom: true, scheduledContextKey: "mesh", currentContextKey: "mesh"))
        // The reader dragged away while the timer was held back.
        #expect(!Policy.shouldRunDeferredFollowScroll(isAtBottom: false, scheduledContextKey: "mesh", currentContextKey: "mesh"))
        // The timeline was switched before the timer fired.
        #expect(!Policy.shouldRunDeferredFollowScroll(isAtBottom: true, scheduledContextKey: "mesh", currentContextKey: "geo:u4pruy"))
    }

    @Test
    func needsScroll_skipsTheBottomRetryOnceTheNewestRowIsOnScreen() {
        #expect(Policy.needsScroll(toNewestRowID: "mesh|m9", bottomRowID: "mesh|m8"))
        #expect(Policy.needsScroll(toNewestRowID: "mesh|m9", bottomRowID: nil))
        // The first scroll landed: the retry would be a queued no-op.
        #expect(!Policy.needsScroll(toNewestRowID: "mesh|m9", bottomRowID: "mesh|m9"))
        // No row to scroll to.
        #expect(!Policy.needsScroll(toNewestRowID: nil, bottomRowID: nil))
    }

    // MARK: - Row callbacks

    @Test
    func isRow_matchesOnlyRowsOfItsOwnContext() {
        #expect(Policy.isRow("mesh|m1", inContext: "mesh"))
        #expect(Policy.isRow("geo:u4pruy|m1", inContext: "geo:u4pruy"))
        #expect(Policy.isRow("dm:0011223344556677|m1", inContext: "dm:0011223344556677"))
        // The old timeline's rows after a switch.
        #expect(!Policy.isRow("geo:u4pruy|m1", inContext: "mesh"))
        #expect(!Policy.isRow("dm:aaaa|m1", inContext: "dm:bbbb"))
        // A context that is a prefix of another is not that context.
        #expect(!Policy.isRow("geo:u4pruyd|m1", inContext: "geo:u4pruy"))
        #expect(!Policy.isRow("mesh", inContext: "mesh"))
    }

    // MARK: - Reactions

    private func reaction(
        mark: Policy.TimelineMark?,
        _ messages: [BitchatMessage],
        newestIsOwn: Bool = false,
        appended: Int = 0,
        windowCount: Int = 10,
        isAtBottom: Bool
    ) -> Policy.TimelineReaction {
        Policy.reaction(
            mark: mark,
            messages: messages,
            newestIsOwn: newestIsOwn,
            appendedCount: appended,
            windowCount: windowCount,
            isAtBottom: isAtBottom
        )
    }

    @Test
    func reaction_landsInATimelineWithoutAMarkInItsContext() {
        // A channel or DM switch: whatever isAtBottom says (the old
        // timeline's rows report on their way out), the list lands.
        #expect(reaction(mark: nil, timeline(0..<10), isAtBottom: false) == .land)
        #expect(reaction(mark: nil, timeline(0..<10), newestIsOwn: true, isAtBottom: true) == .land)
        // Even into an empty timeline.
        #expect(reaction(mark: nil, [], isAtBottom: false) == .land)
    }

    @Test
    func reaction_followsAtTheBottomWheneverTheRenderedRowsMayHaveMoved() {
        let messages = timeline(0..<20)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 10)

        // Appended below the bottom.
        #expect(reaction(mark: mark, messages + timeline(20..<22), appended: 2, isAtBottom: true) == .follow)
        // A late message landing among the visible rows pushes the newest one
        // down: nothing was appended, but the bottom moved.
        let lateAmongVisibleRows = inserting(message(100, at: 18.5), before: 19, in: messages)
        #expect(reaction(mark: mark, lateAmongVisibleRows, isAtBottom: true) == .follow)
        // A removal changes the rows too.
        #expect(reaction(mark: mark, messages.filter { $0.id != "m15" }, isAtBottom: true) == .follow)
    }

    @Test
    func reaction_holdsAtTheBottomWhenTheRenderedRowsAreUnchanged() {
        // At the store cap a late message landing above the window evicts the
        // oldest message, also above it: the rendered rows are the same, and
        // a scroll would be a queued no-op that snaps the next drag back.
        let capped = timeline(0..<20)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: capped, windowCount: 10)
        let lateAboveTheWindow = Array(inserting(message(100, at: 4.5), before: 5, in: capped).dropFirst())

        #expect(reaction(mark: mark, lateAboveTheWindow, isAtBottom: true) == .hold)
    }

    @Test
    func reaction_keepsAScrolledUpReaderInPlace() {
        let messages = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 300)

        #expect(reaction(mark: mark, messages + timeline(10..<13), appended: 3, isAtBottom: false) == .keepPosition)
        #expect(reaction(mark: mark, messages, isAtBottom: false) == .keepPosition)
    }

    @Test
    func reaction_followsTheReadersOwnNewMessageFromAnywhere() {
        let messages = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 300)

        #expect(reaction(mark: mark, messages + [message(10)], newestIsOwn: true, appended: 1, isAtBottom: false) == .follow)
        // A message of mine that was already the newest (m9) does not pull a
        // scrolled-up reader down when late messages land above it.
        let lateAboveMine = inserting(message(100, at: 7.5), before: 8, in: messages)
        #expect(reaction(mark: mark, lateAboveMine, newestIsOwn: true, isAtBottom: false) == .keepPosition)
    }

    @Test
    func reaction_followsOnlyAMessageOfMineThatLandedSinceTheMark() {
        // m8 is mine; m9 after it, the newest seen, is a bridge alias.
        let messages = timeline(0..<10)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: messages, windowCount: 300)

        // The radio copy retracts the alias a batch before it lands itself:
        // m8 is the newest again, but nothing landed since the mark.
        let retracted = Array(messages.dropLast())
        let appended = Policy.appended(since: mark, in: retracted)
        #expect(appended == Policy.Appended())
        #expect(reaction(mark: mark, retracted, newestIsOwn: true, appended: appended.total, isAtBottom: false) == .keepPosition)
        // At the bottom the removal still moves the rows.
        #expect(reaction(mark: mark, retracted, newestIsOwn: true, appended: appended.total, windowCount: 300, isAtBottom: true) == .follow)

        // A message of mine landing in the same change is new.
        let retractedWithMine = retracted + [message(10)]
        let appendedWithMine = Policy.appended(since: mark, in: retractedWithMine)
        #expect(appendedWithMine == Policy.Appended(total: 1, rendered: 1, unseen: 1))
        #expect(reaction(mark: mark, retractedWithMine, newestIsOwn: true, appended: appendedWithMine.total, isAtBottom: false) == .follow)
    }

    @Test
    func reaction_holdsWhenTheTimelineEmptied() {
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: timeline(0..<10), windowCount: 300)

        #expect(reaction(mark: mark, [], isAtBottom: false) == .hold)
        #expect(reaction(mark: mark, [], isAtBottom: true) == .hold)
    }

    @Test
    func isRenderedWindowUnchanged_onlyForAFullWindowOfTheSameRows() {
        let capped = timeline(0..<20)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: capped, windowCount: 10)
        func isUnchanged(_ messages: [BitchatMessage], appended: Int = 0, windowCount: Int = 10) -> Bool {
            Policy.isRenderedWindowUnchanged(since: mark, appendedCount: appended, windowCount: windowCount, in: messages)
        }

        // Late message above the window at the cap (the oldest evicted).
        #expect(isUnchanged(Array(inserting(message(100, at: 4.5), before: 5, in: capped).dropFirst())))
        // Late message inside the window at the cap: its first row moves.
        #expect(!isUnchanged(Array(inserting(message(101, at: 14.5), before: 15, in: capped).dropFirst())))
        // Below the cap any insert changes the count.
        #expect(!isUnchanged(inserting(message(102, at: 4.5), before: 5, in: capped)))
        // Something appended.
        #expect(!isUnchanged(Array((capped + [message(20)]).dropFirst()), appended: 1))
        // The window was resized since the mark.
        #expect(!isUnchanged(capped, windowCount: 12))

        // A timeline shorter than its window renders every message.
        let short = timeline(0..<5)
        let shortMark = Policy.TimelineMark(contextKey: "mesh", messages: short, windowCount: 10)
        #expect(!Policy.isRenderedWindowUnchanged(since: shortMark, appendedCount: 0, windowCount: 10, in: short))
    }

    @Test
    func newestRenderedMessage_skipsConsumedReactionsAndWhitespace() {
        let regular = message(1)
        let whitespace = BitchatMessage(
            id: "ws-1",
            sender: "alice",
            content: "   \n ",
            timestamp: Date(timeIntervalSince1970: 2),
            isRelay: false
        )
        let reactionControl = message(3)

        let resolved = Policy.newestRenderedMessage(
            in: [regular, whitespace, reactionControl],
            consumedControlMessageIDs: [reactionControl.id]
        )
        #expect(resolved?.id == regular.id)

        let noneRendered = Policy.newestRenderedMessage(
            in: [whitespace, reactionControl],
            consumedControlMessageIDs: [reactionControl.id]
        )
        #expect(noneRendered == nil)
    }

    @Test
    func reaction_landsWhenAnEmptyTimelineReceivesItsFirstMessages() {
        let emptyMark = Policy.TimelineMark(contextKey: "dm:alice", messages: [], windowCount: 150)

        #expect(reaction(mark: emptyMark, timeline(0..<20), appended: 20, isAtBottom: true) == .land)
        #expect(reaction(mark: emptyMark, timeline(0..<20), appended: 20, isAtBottom: false) == .land)
    }

    @Test
    func canExpandWindow_blocksWhileLandingIsInFlight() {
        #expect(!Policy.canExpandWindow(
            isRestoringExpansion: false,
            isLandingInFlight: true,
            bottomSettledContextKey: "dm:alice",
            contextKey: "dm:alice"
        ))
        #expect(Policy.canExpandWindow(
            isRestoringExpansion: false,
            isLandingInFlight: false,
            bottomSettledContextKey: "dm:alice",
            contextKey: "dm:alice"
        ))
    }

    @Test
    func needsBottomLanding_prefersViewportGeometryWhenAvailable() {
        // Real UIScrollView geometry overrides LazyVStack prefetch onAppear:
        // still scrolls if physically above maxY, skips if already at maxY.
        #expect(Policy.needsBottomLanding(
            newestRowID: "dm:a|m9",
            bottomRowID: "dm:a|m9",
            isBottomSentinelVisible: true,
            isViewportAtBottom: false
        ))
        #expect(!Policy.needsBottomLanding(
            newestRowID: "dm:a|m9",
            bottomRowID: nil,
            isBottomSentinelVisible: false,
            isViewportAtBottom: true
        ))
        // Fallback when UIScrollView geometry is unavailable (macOS).
        #expect(Policy.needsBottomLanding(
            newestRowID: "dm:a|m9",
            bottomRowID: "dm:a|m9",
            isBottomSentinelVisible: false,
            isViewportAtBottom: nil
        ))
        #expect(!Policy.needsBottomLanding(
            newestRowID: "dm:a|m9",
            bottomRowID: "dm:a|m9",
            isBottomSentinelVisible: true,
            isViewportAtBottom: nil
        ))
    }

    @Test
    func resolvedUnreadBoundary_skipsConsumedReactionsWhitespaceSystemAndSelfMessages() {
        let messages: [BitchatMessage] = [
            message(0, sender: "alice"),
            message(1, sender: "alice"), // consumed reaction
            message(2, sender: "alice", content: "   "),
            message(3, sender: "system"),
            message(4, sender: "me"),
            message(5, sender: "alice"),
            message(6, sender: "system"),
            message(7, sender: "alice")
        ]

        let boundary = Policy.resolvedUnreadBoundary(
            preferredMessageID: "m1",
            in: messages,
            consumedControlMessageIDs: ["m1"],
            isSentByCurrentUser: { $0.sender == "me" }
        )
        #expect(boundary == Policy.UnreadBoundary(firstUnreadMessageID: "m5", unreadCount: 2))

        // Only a consumed reaction after anchor -> no rendered unread boundary.
        let reactionOnly = Policy.resolvedUnreadBoundary(
            preferredMessageID: "m1",
            in: [message(0, sender: "alice"), message(1, sender: "alice")],
            consumedControlMessageIDs: ["m1"],
            isSentByCurrentUser: { $0.sender == "me" }
        )
        #expect(reactionOnly == nil)
    }

    @Test
    func landingTarget_usesUnreadDividerForPrivateOnly() {
        let boundary = Policy.UnreadBoundary(firstUnreadMessageID: "m12", unreadCount: 4)

        #expect(Policy.landingTarget(isPrivate: true, unreadBoundary: boundary) == .unreadDivider(messageID: "m12"))
        #expect(Policy.landingTarget(isPrivate: true, unreadBoundary: nil) == .bottom)
        #expect(Policy.landingTarget(isPrivate: false, unreadBoundary: boundary) == .bottom)
    }

    @Test
    func windowCountIncludingMessage_widensOverLargeUnreadBacklog() {
        let messages = timeline(0..<220)

        // Unread message near index 20 needs 200 + 5 context rows.
        #expect(Policy.windowCountIncludingMessage(current: 150, messageID: "m20", contextAbove: 5, in: messages) == 205)
        // Unread message already inside the 150-row window leaves it unchanged.
        #expect(Policy.windowCountIncludingMessage(current: 150, messageID: "m180", contextAbove: 5, in: messages) == 150)
        // Clamped at timeline length.
        #expect(Policy.windowCountIncludingMessage(current: 150, messageID: "m0", contextAbove: 5, in: messages) == 220)
        // Unknown or nil anchor leaves current window untouched.
        #expect(Policy.windowCountIncludingMessage(current: 150, messageID: nil, in: messages) == 150)
    }

    @Test
    func appended_excludesConsumedReactionControlsFromRenderedAndUnseenWhilePreservingTotal() {
        let initial = timeline(0..<6)
        let mark = Policy.TimelineMark(contextKey: "mesh", messages: initial, windowCount: 10)
        let remoteReaction = message(
            6,
            sender: "alice",
            content: MessageInteractionCodec.encodeReaction(emoji: "👍", toMessageID: "m2")
        )
        let ownReaction = message(
            7,
            sender: "me",
            content: MessageInteractionCodec.encodeReaction(emoji: "🔥", toMessageID: "m3")
        )
        let visibleMessage = message(8, sender: "bob", content: "hello")
        let updated = initial + [remoteReaction, ownReaction, visibleMessage]
        let consumed: Set<String> = [remoteReaction.id, ownReaction.id]

        #expect(!Policy.isUnseenEligible(remoteReaction, consumedControlMessageIDs: consumed))
        #expect(!Policy.isUnseenEligible(ownReaction, consumedControlMessageIDs: consumed))
        #expect(Policy.isUnseenEligible(visibleMessage, consumedControlMessageIDs: consumed))

        let appended = Policy.appended(
            since: mark,
            in: updated,
            consumedControlMessageIDs: consumed
        )
        #expect(appended == Policy.Appended(total: 3, rendered: 1, unseen: 1))
    }

    @Test
    func reaction_keepsScrolledUpReaderInPlaceForOwnAndRemoteReactionControls() {
        // Case 1: newest rendered message before scrolling up was from another peer.
        let remoteTailTimeline = timeline(0..<6)
        let remoteTailMark = Policy.TimelineMark(contextKey: "mesh", messages: remoteTailTimeline, windowCount: 6)
        let ownReaction = message(
            6,
            sender: "me",
            content: MessageInteractionCodec.encodeReaction(emoji: "👍", toMessageID: "m1")
        )
        let withOwnReaction = remoteTailTimeline + [ownReaction]
        let ownReactionConsumed: Set<String> = [ownReaction.id]

        let appendedOwnReaction = Policy.appended(
            since: remoteTailMark,
            in: withOwnReaction,
            consumedControlMessageIDs: ownReactionConsumed
        )
        let newestAfterOwnReaction = Policy.newestRenderedMessage(
            in: withOwnReaction,
            consumedControlMessageIDs: ownReactionConsumed
        )
        #expect(appendedOwnReaction == Policy.Appended(total: 1, rendered: 0, unseen: 0))
        #expect(newestAfterOwnReaction?.id == "m5")
        #expect(
            Policy.reaction(
                mark: remoteTailMark,
                messages: withOwnReaction,
                newestIsOwn: newestAfterOwnReaction?.sender == "me",
                appendedCount: appendedOwnReaction.total,
                renderedAppendedCount: appendedOwnReaction.rendered,
                windowCount: 6,
                isAtBottom: false
            ) == .keepPosition
        )

        // Case 2: newest rendered message before scrolling up was already my own.
        // Appending an own or remote reaction must still keep position instead of
        // yanking the reader back down to the older own message.
        let ownTailTimeline = timeline(0..<5) + [message(5, sender: "me")]
        let ownTailMark = Policy.TimelineMark(contextKey: "mesh", messages: ownTailTimeline, windowCount: 6)
        let remoteReaction = message(
            6,
            sender: "alice",
            content: MessageInteractionCodec.encodeReaction(emoji: "❤️", toMessageID: "m1")
        )
        let withRemoteReaction = ownTailTimeline + [remoteReaction]
        let remoteReactionConsumed: Set<String> = [remoteReaction.id]

        let appendedRemoteReaction = Policy.appended(
            since: ownTailMark,
            in: withRemoteReaction,
            consumedControlMessageIDs: remoteReactionConsumed
        )
        let newestAfterRemoteReaction = Policy.newestRenderedMessage(
            in: withRemoteReaction,
            consumedControlMessageIDs: remoteReactionConsumed
        )
        #expect(appendedRemoteReaction == Policy.Appended(total: 1, rendered: 0, unseen: 0))
        #expect(newestAfterRemoteReaction?.id == "m5")
        #expect(
            Policy.reaction(
                mark: ownTailMark,
                messages: withRemoteReaction,
                newestIsOwn: newestAfterRemoteReaction?.sender == "me",
                appendedCount: appendedRemoteReaction.total,
                renderedAppendedCount: appendedRemoteReaction.rendered,
                windowCount: 6,
                isAtBottom: false
            ) == .keepPosition
        )

        // Case 3: a new own rendered message alongside a reaction still follows.
        let ownMessage = message(7, sender: "me", content: "replying")
        let withOwnMessageAndReaction = ownTailTimeline + [ownMessage, remoteReaction]
        let appendedWithOwnMessage = Policy.appended(
            since: ownTailMark,
            in: withOwnMessageAndReaction,
            consumedControlMessageIDs: remoteReactionConsumed
        )
        let newestWithOwnMessage = Policy.newestRenderedMessage(
            in: withOwnMessageAndReaction,
            consumedControlMessageIDs: remoteReactionConsumed
        )
        #expect(appendedWithOwnMessage == Policy.Appended(total: 2, rendered: 1, unseen: 1))
        #expect(newestWithOwnMessage?.id == ownMessage.id)
        #expect(
            Policy.reaction(
                mark: ownTailMark,
                messages: withOwnMessageAndReaction,
                newestIsOwn: newestWithOwnMessage?.sender == "me",
                appendedCount: appendedWithOwnMessage.total,
                renderedAppendedCount: appendedWithOwnMessage.rendered,
                windowCount: 6,
                isAtBottom: false
            ) == .follow
        )
    }

    @Test
    func shouldScrollToBottomForComposer_scrollsOnFocusReplyAndScrolledUpTypingWithoutFightingSplitOrBottom() {
        // Inactive list (e.g. #mesh beside an open DM in Duo split mode) never scrolls.
        #expect(!Policy.shouldScrollToBottomForComposer(
            trigger: .focusGained,
            actionsTargetThisList: false,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: false
        ))
        #expect(!Policy.shouldScrollToBottomForComposer(
            trigger: .typing,
            actionsTargetThisList: false,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: false
        ))

        // Focusing composer or picking a reply target scrolls even while landing is in flight
        // (e.g. interrupting an unread-divider landing when the user immediately taps Reply).
        #expect(Policy.shouldScrollToBottomForComposer(
            trigger: .focusGained,
            actionsTargetThisList: true,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: true
        ))
        #expect(Policy.shouldScrollToBottomForComposer(
            trigger: .replyTargetSelected,
            actionsTargetThisList: true,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: true
        ))

        // Typing scrolls whenever the viewport is not physically at the bottom.
        #expect(Policy.shouldScrollToBottomForComposer(
            trigger: .typing,
            actionsTargetThisList: true,
            isAtBottom: true,
            isViewportAtBottom: false,
            isLandingInFlight: false
        ))
        #expect(Policy.shouldScrollToBottomForComposer(
            trigger: .typing,
            actionsTargetThisList: true,
            isAtBottom: false,
            isViewportAtBottom: nil,
            isLandingInFlight: false
        ))
        // Typing is a no-op when already at the bottom or while a landing pass is already running.
        #expect(!Policy.shouldScrollToBottomForComposer(
            trigger: .typing,
            actionsTargetThisList: true,
            isAtBottom: true,
            isViewportAtBottom: true,
            isLandingInFlight: false
        ))
        #expect(!Policy.shouldScrollToBottomForComposer(
            trigger: .typing,
            actionsTargetThisList: true,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: true
        ))

        // Keyboard appearance respects manual drag interruption until the user resumes typing/focusing.
        #expect(Policy.shouldScrollToBottomForComposer(
            trigger: .keyboardShown,
            actionsTargetThisList: true,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: false,
            userScrolledUpSinceComposerFocus: false
        ))
        #expect(!Policy.shouldScrollToBottomForComposer(
            trigger: .keyboardShown,
            actionsTargetThisList: true,
            isAtBottom: false,
            isViewportAtBottom: false,
            isLandingInFlight: false,
            userScrolledUpSinceComposerFocus: true
        ))
    }

    @Test
    func shouldPinBottomOnViewportResize_survivesPrematureOnDisappearWhenComposerShrinksViewport() {
        // Already at bottom -> pins on resize unless a landing pass is already running.
        #expect(Policy.shouldPinBottomOnViewportResize(
            wasAtBottom: true,
            isComposerFocusedForThisList: false,
            didViewportShrink: true,
            isLandingInFlight: false
        ))
        #expect(!Policy.shouldPinBottomOnViewportResize(
            wasAtBottom: true,
            isComposerFocusedForThisList: true,
            didViewportShrink: true,
            isLandingInFlight: true
        ))

        // Even if LazyVStack's onDisappear flipped `wasAtBottom` to false before geometry fired,
        // shrinking while the composer is focused still pins the bottom.
        #expect(Policy.shouldPinBottomOnViewportResize(
            wasAtBottom: false,
            isComposerFocusedForThisList: true,
            didViewportShrink: true,
            isLandingInFlight: false,
            userScrolledUpSinceComposerFocus: false
        ))

        // Dismissing the keyboard (viewport expands) or manually dragging up does NOT yank back down.
        #expect(!Policy.shouldPinBottomOnViewportResize(
            wasAtBottom: false,
            isComposerFocusedForThisList: true,
            didViewportShrink: false,
            isLandingInFlight: false,
            userScrolledUpSinceComposerFocus: false
        ))
        #expect(!Policy.shouldPinBottomOnViewportResize(
            wasAtBottom: false,
            isComposerFocusedForThisList: true,
            didViewportShrink: true,
            isLandingInFlight: false,
            userScrolledUpSinceComposerFocus: true
        ))
    }

    // MARK: - ScrollViewportMetrics & ScrollViewportMonitor

    @Test
    func scrollViewportMetrics_rejectsEmptyOrNonFiniteViewport() {
        let zeroHeight = ScrollGeometry(
            contentOffset: .zero,
            contentSize: CGSize(width: 320, height: 1200),
            contentInsets: EdgeInsets(top: 56, leading: 0, bottom: 72, trailing: 0),
            containerSize: CGSize(width: 320, height: 0)
        )
        let nanHeight = ScrollGeometry(
            contentOffset: .zero,
            contentSize: CGSize(width: 320, height: 1200),
            contentInsets: EdgeInsets(),
            containerSize: CGSize(width: 320, height: CGFloat.nan)
        )

        #expect(ScrollViewportMetrics(geometry: zeroHeight) == nil)
        #expect(ScrollViewportMetrics(geometry: nanHeight) == nil)
    }

    @Test
    func scrollViewportMetrics_detectsShortTimelineAndBottomTolerance() {
        let insets = EdgeInsets(top: 50, leading: 0, bottom: 80, trailing: 0)

        // Short timeline (200pt content in 470pt inset viewport): always at bottom, no overflow.
        let shortTimeline = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: -50),
            contentSize: CGSize(width: 300, height: 200),
            contentInsets: insets,
            containerSize: CGSize(width: 300, height: 600)
        )
        #expect(ScrollViewportMetrics(geometry: shortTimeline) == ScrollViewportMetrics(
            isAtBottom: true,
            hasScrollableOverflow: false
        ))

        // Tall timeline (1000pt content, maxY = 1000 - 600 + 80 = 480).
        let atBottom = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 472), // exactly at 8pt tolerance
            contentSize: CGSize(width: 300, height: 1000),
            contentInsets: insets,
            containerSize: CGSize(width: 300, height: 600)
        )
        #expect(ScrollViewportMetrics(geometry: atBottom) == ScrollViewportMetrics(
            isAtBottom: true,
            hasScrollableOverflow: true
        ))

        let scrolledUp = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 471), // 9pt above maxY
            contentSize: CGSize(width: 300, height: 1000),
            contentInsets: insets,
            containerSize: CGSize(width: 300, height: 600)
        )
        #expect(ScrollViewportMetrics(geometry: scrolledUp) == ScrollViewportMetrics(
            isAtBottom: false,
            hasScrollableOverflow: true
        ))
    }

    @Test @MainActor
    func scrollViewportMonitor_tracksMetricsAndUserScrollPhases() {
        let monitor = ScrollViewportMonitor()
        #expect(monitor.isAtBottom == nil)
        #expect(monitor.hasScrollableOverflow == nil)

        let metrics = ScrollViewportMetrics(
            geometry: ScrollGeometry(
                contentOffset: CGPoint(x: 0, y: 480),
                contentSize: CGSize(width: 300, height: 1000),
                contentInsets: EdgeInsets(top: 50, leading: 0, bottom: 80, trailing: 0),
                containerSize: CGSize(width: 300, height: 600)
            )
        )
        monitor.update(metrics)
        #expect(monitor.isAtBottom == true)
        #expect(monitor.hasScrollableOverflow == true)

        var interactionCount = 0
        monitor.onUserInteraction = { interactionCount += 1 }

        monitor.handleScrollPhaseChange(.idle)
        monitor.handleScrollPhaseChange(.animating)
        monitor.handleScrollPhaseChange(.decelerating)
        #expect(interactionCount == 0)

        monitor.handleScrollPhaseChange(.tracking)
        monitor.handleScrollPhaseChange(.interacting)
        #expect(interactionCount == 2)

        monitor.reset()
        #expect(monitor.isAtBottom == nil)
        #expect(monitor.hasScrollableOverflow == nil)
    }

    @Test
    func restingAndExpandedWindowCounts_respectActiveUnreadBacklogFloor() {
        let messages = timeline(0..<450)

        // 320 unread messages (`m130`..`m449`): resting at bottom keeps 325 rows
        // instead of shrinking to 150, and drops back to 150 once anchor clears.
        #expect(Policy.restingWindowCountAtBottom(
            initialCount: 150,
            unreadAnchorMessageID: "m130",
            contextAbove: 5,
            in: messages
        ) == 325)
        #expect(Policy.restingWindowCountAtBottom(
            initialCount: 150,
            unreadAnchorMessageID: nil,
            contextAbove: 5,
            in: messages
        ) == 150)

        // Even if stored `current` was 150 while `m130` forced 325 rendered rows,
        // expanding steps from 325 (+150 -> clamped to 450) instead of 150 + 150 = 300.
        #expect(Policy.expandedWindowCount(
            current: 150,
            step: 150,
            unreadAnchorMessageID: "m130",
            contextAbove: 5,
            in: messages
        ) == 450)

        // Mid-sized unread backlog (`m240`, 215 rendered rows) steps a full +150 to 365.
        #expect(Policy.expandedWindowCount(
            current: 150,
            step: 150,
            unreadAnchorMessageID: "m240",
            contextAbove: 5,
            in: messages
        ) == 365)
    }

    @Test
    func renderedWindowCount_preservesMarkedFirstRowWithoutDoubleCountingUnreadFloorGrowth() {
        let initial = timeline(0..<400)
        // Unread anchor `m80` + 5 context rows => 325-row window starting at `m75`.
        let initialWindow = Policy.windowCountIncludingMessage(
            current: 150,
            messageID: "m80",
            contextAbove: 5,
            in: initial
        )
        #expect(initialWindow == 325)
        let mark = Policy.TimelineMark(contextKey: "dm:peer", messages: initial, windowCount: initialWindow)
        #expect(mark.windowFirstMessageID == "m75")

        // Appending 20 messages while scrolled up must keep `m75` first (345 rows),
        // not double-add 20 on top of the grown unread floor (365 rows / `m55`).
        let grown = timeline(0..<420)
        let bodyCount = Policy.renderedWindowCount(
            storedCount: initialWindow,
            unreadAnchorMessageID: "m80",
            contextAbove: 5,
            isAtBottom: false,
            mark: mark,
            appendedCount: 0,
            in: grown
        )
        let changeCount = Policy.renderedWindowCount(
            storedCount: initialWindow,
            unreadAnchorMessageID: "m80",
            contextAbove: 5,
            isAtBottom: false,
            mark: mark,
            appendedCount: 20,
            in: grown
        )
        #expect(bodyCount == 345)
        #expect(changeCount == 345)
        #expect(grown.suffix(changeCount).first?.id == "m75")

        // If the reader had expanded further up to `m65` (335 rows), incoming
        // messages preserve `m65` (355 rows) in both `body` and `onTimelineChange`.
        let expandedMark = Policy.TimelineMark(contextKey: "dm:peer", messages: initial, windowCount: 335)
        #expect(expandedMark.windowFirstMessageID == "m65")
        let expandedBodyCount = Policy.renderedWindowCount(
            storedCount: 335,
            unreadAnchorMessageID: "m80",
            contextAbove: 5,
            isAtBottom: false,
            mark: expandedMark,
            appendedCount: 0,
            in: grown
        )
        let expandedChangeCount = Policy.renderedWindowCount(
            storedCount: 335,
            unreadAnchorMessageID: "m80",
            contextAbove: 5,
            isAtBottom: false,
            mark: expandedMark,
            appendedCount: 20,
            in: grown
        )
        #expect(expandedBodyCount == 355)
        #expect(expandedChangeCount == 355)
        #expect(grown.suffix(expandedChangeCount).first?.id == "m65")
    }
}
