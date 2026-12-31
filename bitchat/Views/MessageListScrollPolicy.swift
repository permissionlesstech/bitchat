//
// MessageListScrollPolicy.swift
// bitchat
//
// The pure rules behind MessageListView's scroll position: how many messages
// arrived since the list last looked, how wide the window must be to keep a
// scrolled-up reader's rows in place, and when the top row may expand the
// window. Kept free of SwiftUI so the rules are unit-testable.
//

import BitFoundation
import Foundation

enum MessageListScrollPolicy {
    /// What the list saw at its last look at a timeline.
    struct TimelineMark: Equatable {
        /// Conversation the mark belongs to; a mark never carries across.
        let contextKey: String
        /// Newest message at the time (nil: the timeline was empty), and its
        /// timestamp to fall back on if that message is gone by the next look.
        let newestMessageID: String?
        let newestTimestamp: Date?
        /// First message of the window at the time, and the window size it
        /// was taken at: a window resized since then voids it.
        let windowFirstMessageID: String?
        let windowCount: Int
        /// Messages in the timeline at the time.
        let count: Int
    }

    /// Messages that landed after a mark's newest message.
    struct Appended: Equatable {
        /// Every such message: rows the window has to make room for.
        var total = 0
        /// Messages that render a row (excluding whitespace-only and consumed
        /// reaction control messages).
        var rendered = 0
        /// Those the jump-to-latest pill counts.
        var unseen = 0
    }

    /// What the list does about a change to the timeline it shows.
    enum TimelineReaction: Equatable {
        /// A timeline the list was not showing: land at its newest message.
        case land
        /// Scroll to the newest row.
        case follow
        /// Keep a scrolled-up reader's rows in place and count what's new.
        case keepPosition
        /// Leave the scroll alone: the rendered rows did not change.
        case hold
    }

    /// Resolved unread boundary for a private conversation session: the first
    /// rendered message from another participant at or after the recorded
    /// unread anchor, plus the count of unread human messages from there on.
    struct UnreadBoundary: Equatable {
        let firstUnreadMessageID: String
        let unreadCount: Int
    }

    /// Where an entering or re-landing chat timeline should scroll.
    enum LandingTarget: Equatable {
        /// Scroll to the newest message at the bottom of the timeline.
        case bottom
        /// Scroll to the inline unread divider above `messageID`.
        case unreadDivider(messageID: String)
    }

    /// The reaction to a timeline change. `mark` is the mark taken in this
    /// timeline's context, if any; `appendedCount` what `appended(since:in:)`
    /// counted after it; `renderedAppendedCount` the subset that actually
    /// rendered a row (defaults to `appendedCount`); `windowCount` the window
    /// size the list renders.
    static func reaction(
        mark: TimelineMark?,
        messages: [BitchatMessage],
        newestIsOwn: Bool,
        appendedCount: Int,
        renderedAppendedCount: Int? = nil,
        windowCount: Int,
        isAtBottom: Bool
    ) -> TimelineReaction {
        // No mark here: the list arrives from another timeline (a channel or
        // DM switch), whatever the old timeline's row callbacks did to
        // isAtBottom on the way out.
        guard let mark else { return .land }
        // Emptied (e.g. /clear): nothing to scroll to.
        guard !messages.isEmpty else { return .hold }
        // Transitioning from an empty timeline to its first populated batch
        // (e.g., cold-launch encrypted history restore or initial room
        // backfill) needs a full landing pass rather than a single-shot follow.
        if mark.count == 0 {
            return .land
        }
        // A new message of mine takes the reader to it from anywhere. New
        // means a rendered message appended since the mark (the newest
        // rendered message is then the last one counted): an older message of
        // mine that a removal or hidden control message left newest is not.
        if newestIsOwn && (renderedAppendedCount ?? appendedCount) > 0 {
            return .follow
        }
        if !isAtBottom {
            return .keepPosition
        }
        // At the bottom, follow any change that can move the rendered rows: a
        // late message landing among the visible rows pushes the newest one
        // off screen. Only provably unchanged rows skip the scroll, which
        // would be a no-op, and a no-op scrollTo stays queued until the next
        // layout pass: the reader's next drag, which it snaps back down.
        let isWindowUnchanged = isRenderedWindowUnchanged(
            since: mark,
            appendedCount: appendedCount,
            windowCount: windowCount,
            in: messages
        )
        return isWindowUnchanged ? .hold : .follow
    }

    /// Whether the window rendered at the bottom (the last `windowCount`
    /// messages) holds exactly the rows it held at `mark`: nothing appended,
    /// the same message count, a full window starting at the same message.
    /// True for a late message landing above the window at the store cap
    /// (it evicts the oldest message, also above the window).
    static func isRenderedWindowUnchanged(
        since mark: TimelineMark,
        appendedCount: Int,
        windowCount: Int,
        in messages: [BitchatMessage]
    ) -> Bool {
        appendedCount == 0
            && mark.count == messages.count
            && mark.windowCount == windowCount
            && messages.count >= windowCount
            && mark.windowFirstMessageID == messages.suffix(windowCount).first?.id
    }

    /// Whether a row ID (`"<context>|<message id>"`) belongs to the timeline
    /// of `contextKey`. Row callbacks lag a switch, so the list checks them
    /// against the context it has landed in.
    static func isRow(_ rowID: String, inContext contextKey: String) -> Bool {
        rowID.hasPrefix(contextKey + "|")
    }

    /// Whether the retry of a scroll to the bottom has anything to do: not
    /// once the newest row is the one confirmed on screen, where the
    /// scrollTo would be a no-op that stays queued until the reader's next
    /// drag.
    static func needsScroll(toNewestRowID newestRowID: String?, bottomRowID: String?) -> Bool {
        guard let newestRowID else { return false }
        return newestRowID != bottomRowID
    }

    /// Whether a bottom landing retry still needs to scroll. When real
    /// `UIScrollView` geometry (`isViewportAtBottom`) is available on iOS,
    /// trust it directly so `LazyVStack` prefetch callbacks never suppress a
    /// needed scroll AND already-at-bottom viewports never queue a no-op
    /// `scrollTo`. Falls back to sentinel + row confirmation on macOS.
    static func needsBottomLanding(
        newestRowID: String?,
        bottomRowID: String?,
        isBottomSentinelVisible: Bool,
        isViewportAtBottom: Bool?
    ) -> Bool {
        guard let newestRowID else { return false }
        if let isViewportAtBottom {
            return !isViewportAtBottom
        }
        return !isBottomSentinelVisible || newestRowID != bottomRowID
    }

    /// Resolves the first rendered unread message and count starting from
    /// `preferredMessageID`. Skips consumed reaction controls, whitespace-only
    /// messages, and the current user's own messages.
    static func resolvedUnreadBoundary(
        preferredMessageID: String?,
        in messages: [BitchatMessage],
        consumedControlMessageIDs: Set<String>,
        isSentByCurrentUser: (BitchatMessage) -> Bool
    ) -> UnreadBoundary? {
        guard let preferredMessageID,
              let startIndex = messages.firstIndex(where: { $0.id == preferredMessageID }) else {
            return nil
        }
        var firstRenderedID: String?
        var count = 0
        for message in messages[startIndex...] {
            guard message.content.hasNonWhitespaceContent,
                  !consumedControlMessageIDs.contains(message.id) else {
                continue
            }
            let isOwn = isSentByCurrentUser(message)
            if firstRenderedID == nil {
                guard !isOwn, isUnseenEligible(message) else { continue }
                firstRenderedID = message.id
            }
            if !isOwn && isUnseenEligible(message) {
                count += 1
            }
        }
        guard let firstRenderedID, count > 0 else { return nil }
        return UnreadBoundary(firstUnreadMessageID: firstRenderedID, unreadCount: count)
    }

    /// Landing target for a conversation: DMs and groups land on their first
    /// unread divider when unread messages exist; public channels always land
    /// at the bottom.
    static func landingTarget(
        isPrivate: Bool,
        unreadBoundary: UnreadBoundary?
    ) -> LandingTarget {
        guard isPrivate, let unreadBoundary else { return .bottom }
        return .unreadDivider(messageID: unreadBoundary.firstUnreadMessageID)
    }

    /// Minimum suffix window count required so `messageID` (plus `contextAbove`
    /// earlier messages) is rendered in the viewport.
    static func windowCountIncludingMessage(
        current: Int,
        messageID: String?,
        contextAbove: Int = 5,
        in messages: [BitchatMessage]
    ) -> Int {
        guard let messageID,
              let index = messages.firstIndex(where: { $0.id == messageID }) else {
            return current
        }
        let needed = min(messages.count, messages.count - index + max(0, contextAbove))
        return max(current, needed)
    }

    /// Target window size when the reader returns to the bottom: trims extra
    /// history expanded above the viewport while keeping any active unread
    /// boundary (plus `contextAbove` rows) inside the rendered window.
    static func restingWindowCountAtBottom(
        initialCount: Int,
        unreadAnchorMessageID: String?,
        contextAbove: Int = 5,
        in messages: [BitchatMessage]
    ) -> Int {
        windowCountIncludingMessage(
            current: initialCount,
            messageID: unreadAnchorMessageID,
            contextAbove: contextAbove,
            in: messages
        )
    }

    /// Next window size when the top rendered row triggers history expansion:
    /// steps by `step` above the effective rendered window (floored by any
    /// active unread boundary) rather than raw stored `current`, so unread
    /// backlogs wider than `current + step` still expand older history.
    static func expandedWindowCount(
        current: Int,
        step: Int,
        unreadAnchorMessageID: String?,
        contextAbove: Int = 5,
        in messages: [BitchatMessage]
    ) -> Int {
        let effectiveCurrent = windowCountIncludingMessage(
            current: current,
            messageID: unreadAnchorMessageID,
            contextAbove: contextAbove,
            in: messages
        )
        return min(messages.count, effectiveCurrent + max(0, step))
    }

    /// Window size to render and record for the current timeline state.
    /// When scrolled up (`!isAtBottom`), preserves `mark`'s first visible row
    /// against `storedCount` *before* applying any active unread-boundary floor,
    /// so incoming traffic does not double-count `appendedCount` on top of an
    /// unread floor that already grew with `messages.count`.
    static func renderedWindowCount(
        storedCount: Int,
        unreadAnchorMessageID: String?,
        contextAbove: Int = 5,
        isAtBottom: Bool,
        mark: TimelineMark?,
        appendedCount: Int,
        in messages: [BitchatMessage]
    ) -> Int {
        let preservedCount = isAtBottom
            ? storedCount
            : windowCountKeepingFirstRow(
                current: storedCount,
                mark: mark,
                appendedCount: appendedCount,
                in: messages
            )
        return windowCountIncludingMessage(
            current: preservedCount,
            messageID: unreadAnchorMessageID,
            contextAbove: contextAbove,
            in: messages
        )
    }

    /// The newest message that actually renders a row (excluding whitespace-only
    /// messages and consumed reaction control messages).
    static func newestRenderedMessage(
        in messages: [BitchatMessage],
        consumedControlMessageIDs: Set<String>
    ) -> BitchatMessage? {
        messages.last {
            $0.content.hasNonWhitespaceContent && !consumedControlMessageIDs.contains($0.id)
        }
    }

    /// Messages the unseen counters may book as "new": rows that render as
    /// human messages. System lines render as narration, whitespace-only
    /// content never renders, and consumed reaction control messages fold
    /// into their target row, so none belong in the pill count.
    static func isUnseenEligible(
        _ message: BitchatMessage,
        consumedControlMessageIDs: Set<String> = []
    ) -> Bool {
        message.sender != "system"
            && message.content.hasNonWhitespaceContent
            && !consumedControlMessageIDs.contains(message.id)
    }

    /// Messages after `mark`'s newest one. Located by ID, not by count: at
    /// the store cap every append evicts the oldest message, so the count
    /// stops moving. If that message is gone (evicted by a burst larger than
    /// the cap, or removed), everything newer than its timestamp counts.
    static func appended(
        since mark: TimelineMark,
        in messages: [BitchatMessage],
        consumedControlMessageIDs: Set<String> = []
    ) -> Appended {
        let start: Int
        if let newestID = mark.newestMessageID, let newestTimestamp = mark.newestTimestamp {
            if let index = messages.lastIndex(where: { $0.id == newestID }) {
                start = index + 1
            } else {
                // The timeline is timestamp-ordered.
                start = (messages.lastIndex(where: { $0.timestamp <= newestTimestamp }) ?? -1) + 1
            }
        } else {
            start = 0
        }

        var appended = Appended()
        for message in messages[start...] {
            appended.total += 1
            if message.content.hasNonWhitespaceContent && !consumedControlMessageIDs.contains(message.id) {
                appended.rendered += 1
            }
            if isUnseenEligible(message, consumedControlMessageIDs: consumedControlMessageIDs) {
                appended.unseen += 1
            }
        }
        return appended
    }

    /// Window size that keeps a scrolled-up reader's rows in place. The
    /// window is a suffix of the timeline, so every message landing below its
    /// first row (appended, or a late one inserted mid-timeline) would push
    /// that row out of the top and shift everything on screen up a row.
    /// While `mark` still describes the window, its first message stays
    /// first; otherwise the window grows by `appendedCount`. Never shrinks,
    /// never grows past the timeline.
    static func windowCountKeepingFirstRow(
        current: Int,
        mark: TimelineMark?,
        appendedCount: Int,
        in messages: [BitchatMessage]
    ) -> Int {
        let needed: Int
        if let mark,
           mark.windowCount == current,
           let firstID = mark.windowFirstMessageID,
           let index = messages.lastIndex(where: { $0.id == firstID }) {
            needed = messages.count - index
        } else {
            needed = current + appendedCount
        }
        return max(current, min(messages.count, needed))
    }

    /// Whether the window's first row coming on screen may grow the window.
    /// Not while an earlier expansion's position restore is still queued: the
    /// rows it inserted put a new first row on screen at once, and expanding
    /// again cascades straight to the oldest message. Not while an initial or
    /// notification landing pass is still settling, and not before the list
    /// has settled in this context: the initial scroll down to the newest row
    /// starts with the top rows on screen.
    static func canExpandWindow(
        isRestoringExpansion: Bool,
        isLandingInFlight: Bool = false,
        bottomSettledContextKey: String?,
        contextKey: String
    ) -> Bool {
        !isRestoringExpansion && !isLandingInFlight && bottomSettledContextKey == contextKey
    }

    /// Whether a throttled follow-scroll should still run when its timer
    /// fires. The timer is held back while a drag is tracking, so by then the
    /// reader may have scrolled away from the bottom or switched timelines.
    static func shouldRunDeferredFollowScroll(
        isAtBottom: Bool,
        scheduledContextKey: String,
        currentContextKey: String
    ) -> Bool {
        isAtBottom && scheduledContextKey == currentContextKey
    }

    /// Composer interactions that can request pinning the timeline to the bottom.
    enum ComposerScrollTrigger: Equatable {
        /// The composer input just gained focus (`false -> true`).
        case focusGained
        /// The user selected a message to reply to (`replyTarget` became active).
        case replyTargetSelected
        /// The user typed non-empty text while the composer is focused.
        case typing
        /// The iOS keyboard frame appeared or changed while the composer is focused.
        case keyboardShown
    }

    /// Whether a composer interaction should scroll the timeline to the bottom.
    ///
    /// - Enforces `actionsTargetThisList` so typing in a split-view DM pane
    ///   never scrolls the adjacent public channel.
    /// - For focus gain and reply-target selection, always returns `true` so
    ///   the settling checkpoints cover the upcoming keyboard / reply-banner
    ///   animation even before `UIScrollView` begins overflowing.
    /// - For typing, skips work when already physically at the bottom or when
    ///   a bottom landing pass is already in flight (avoiding per-keystroke work).
    /// - For keyboard appearance, respects manual drag interruption
    ///   (`userScrolledUpSinceComposerFocus`).
    static func shouldScrollToBottomForComposer(
        trigger: ComposerScrollTrigger,
        actionsTargetThisList: Bool,
        isAtBottom: Bool,
        isViewportAtBottom: Bool?,
        isLandingInFlight: Bool,
        userScrolledUpSinceComposerFocus: Bool = false
    ) -> Bool {
        guard actionsTargetThisList else { return false }
        switch trigger {
        case .focusGained, .replyTargetSelected:
            return true
        case .typing:
            guard !isLandingInFlight else { return false }
            if let isViewportAtBottom {
                return !isViewportAtBottom
            }
            return !isAtBottom
        case .keyboardShown:
            guard !userScrolledUpSinceComposerFocus, !isLandingInFlight else { return false }
            if let isViewportAtBottom {
                return !isViewportAtBottom
            }
            return true
        }
    }

    /// Whether a viewport size or bottom-inset change should re-pin the list
    /// to the bottom. Covers both already-at-bottom lists and focused composers
    /// whose viewport just shrank (keyboard, reply banner, or multiline growth),
    /// even if `LazyVStack`'s `.onDisappear` already flipped `isAtBottom` before
    /// geometry callbacks ran.
    static func shouldPinBottomOnViewportResize(
        wasAtBottom: Bool,
        isComposerFocusedForThisList: Bool,
        didViewportShrink: Bool,
        isLandingInFlight: Bool,
        userScrolledUpSinceComposerFocus: Bool = false
    ) -> Bool {
        guard !isLandingInFlight else { return false }
        if wasAtBottom {
            return true
        }
        return didViewportShrink
            && isComposerFocusedForThisList
            && !userScrolledUpSinceComposerFocus
    }
}

extension MessageListScrollPolicy.TimelineMark {
    /// Marks `messages` as seen, with the window taken at `windowCount`.
    init(contextKey: String, messages: [BitchatMessage], windowCount: Int) {
        self.init(
            contextKey: contextKey,
            newestMessageID: messages.last?.id,
            newestTimestamp: messages.last?.timestamp,
            windowFirstMessageID: messages.suffix(windowCount).first?.id,
            windowCount: windowCount,
            count: messages.count
        )
    }

    /// The same mark with the window re-taken at `windowCount` (after the
    /// window was resized without anything new being seen).
    func withWindowCount(_ windowCount: Int, in messages: [BitchatMessage]) -> Self {
        Self(
            contextKey: contextKey,
            newestMessageID: newestMessageID,
            newestTimestamp: newestTimestamp,
            windowFirstMessageID: messages.suffix(windowCount).first?.id,
            windowCount: windowCount,
            count: count
        )
    }
}
