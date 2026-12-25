//
// MessageListView+ScrollPolicy.swift
// bitchat
//

import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

extension MessageListContentView {
    func unreadMessagesDivider(count: Int) -> some View {
        let label = count == 1
            ? String(
                localized: "content.unread.divider_one",
                defaultValue: "1 unread message",
                comment: "Divider label above a single unread message when opening a private chat"
            )
            : String(
                format: String(
                    localized: "content.unread.divider_many",
                    defaultValue: "%lld unread messages",
                    comment: "Divider label above multiple unread messages when opening a private chat"
                ),
                locale: .current,
                count
            )

        return HStack(spacing: 8) {
            Rectangle()
                .fill(palette.accent.opacity(0.35))
                .frame(height: 1)

            if theme.usesGlassChrome {
                Text(verbatim: label)
                    .bitchatFont(size: 11, weight: .semibold)
                    .foregroundColor(palette.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(palette.accent.opacity(0.12))
                    .clipShape(Capsule())
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(verbatim: label)
                    .bitchatFont(size: 11, weight: .semibold)
                    .foregroundColor(palette.accent)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Rectangle()
                .fill(palette.accent.opacity(0.35))
                .frame(height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isHeader)
    }

    func expandWindow(ifNeededFor message: BitchatMessage,
                      allMessages: [BitchatMessage],
                      privatePeer: PeerID?,
                      proxy: ScrollViewProxy) {
        let contextKey = liveContextKey(privatePeer)
        guard MessageListScrollPolicy.canExpandWindow(
            isRestoringExpansion: isRestoringExpansion,
            isLandingInFlight: isLandingInFlight,
            bottomSettledContextKey: bottomSettledContextKey,
            contextKey: contextKey
        ) else { return }

        let storedCount = liveWindowCount(privatePeer)
        let unreadAnchorID = currentUnreadBoundary(
            for: privatePeer,
            contextKey: contextKey,
            messages: allMessages
        )?.firstUnreadMessageID
        let effectiveCurrent = MessageListScrollPolicy.windowCountIncludingMessage(
            current: storedCount,
            messageID: unreadAnchorID,
            in: allMessages
        )
        let newCount = MessageListScrollPolicy.expandedWindowCount(
            current: storedCount,
            step: TransportConfig.uiWindowStepCount,
            unreadAnchorMessageID: unreadAnchorID,
            in: allMessages
        )
        guard newCount > effectiveCurrent else { return }
        setWindowCount(newCount, privatePeer)
        // The window's first row moved up with it: re-take the mark's window
        // so a scrolled-up reader keeps holding the new first row.
        timelineMark = contextMark(for: contextKey)?.withWindowCount(newCount, in: allMessages)

        // Until the restore below lands, the rows just inserted above leave a
        // new first row on screen; it must not expand the window again.
        let preserveID = "\(contextKey)|\(message.id)"
        isRestoringExpansion = true
        DispatchQueue.main.async {
            proxy.scrollTo(preserveID, anchor: .top)
            isRestoringExpansion = false
        }
    }

    func handleOpenURL(_ url: URL) {
        guard url.scheme == "bitchat" else { return }
        guard let models = appEnvironmentModels.require("MessageListContentView.handleOpenURL") else { return }
        guard !models.appChromeModel.panicWipeBlocked else { return }
        switch url.host {
        case "user":
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let peerID = PeerID(str: id.removingPercentEncoding ?? id)
            let displayName = conversationUIModel.senderDisplayName(
                for: peerID,
                fallbackMessages: liveMessages(privatePeer)
            )

            if !conversationUIModel.isSelfSender(peerID: peerID, displayName: displayName) {
                selectedProfileTarget = MessageSenderProfileTarget(
                    peerID: peerID,
                    fallbackDisplayName: displayName
                )
            }

        case "geohash":
            let gh = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            guard Geohash.isValidGeohash(gh) else { return }
            models.locationChannelsModel.openLocationChannel(for: gh)

        default:
            return
        }
    }

    func currentUnreadBoundary(
        for privatePeer: PeerID?,
        contextKey: String,
        messages: [BitchatMessage]
    ) -> MessageListScrollPolicy.UnreadBoundary? {
        guard privatePeer != nil else { return nil }
        let consumed = reactionCache.summary(
            contextKey: contextKey,
            messages: messages,
            isCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
        ).consumedControlMessageIDs
        return MessageListScrollPolicy.resolvedUnreadBoundary(
            preferredMessageID: liveUnreadAnchorMessageID(privatePeer),
            in: messages,
            consumedControlMessageIDs: consumed,
            isSentByCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
        )
    }

    func performLandingScroll(
        target: MessageListScrollPolicy.LandingTarget,
        contextKey: String,
        privatePeer: PeerID?,
        proxy: ScrollViewProxy
    ) {
        switch target {
        case .bottom:
            guard newestRowID(for: privatePeer) != nil else { return }
            proxy.scrollTo(Self.bottomAnchorID(for: contextKey), anchor: .bottom)
        case .unreadDivider(let anchorMessageID):
            // Target the ForEach row's direct LazyVStack ID rather than a nested
            // child ID: LazyVStack can only resolve unmaterialized scroll targets
            // at its direct child level, and the unread divider sits at the top
            // of this row's VStack so `.top` aligns directly to the divider.
            proxy.scrollTo("\(contextKey)|\(anchorMessageID)", anchor: .top)
        }
    }

    func cancelLanding() {
        landingTask?.cancel()
        landingTask = nil
        isLandingInFlight = false
    }

    /// Releases the initial landing pass once the reader actively takes over
    /// viewport control (drag or jump), marking the current context as settled
    /// so upward scrolling can immediately expand older history.
    func handleUserInterruptedLanding() {
        let wasLandingInFlight = isLandingInFlight
        if !userInterruptedLanding {
            userInterruptedLanding = true
        }
        if isTextFieldFocused.wrappedValue {
            userScrolledUpSinceComposerFocus = true
        }
        if wasLandingInFlight || landingTask != nil {
            cancelLanding()
        }
        let currentContextKey = liveContextKey(privatePeer)
        if bottomSettledContextKey != currentContextKey {
            bottomSettledContextKey = currentContextKey
        }
        if wasLandingInFlight {
            isAtBottom = viewportMonitor.isAtBottom ?? isBottomSentinelVisible
        }
    }

    func handleComposerScrollTrigger(
        _ trigger: MessageListScrollPolicy.ComposerScrollTrigger,
        on proxy: ScrollViewProxy,
        privatePeer: PeerID?
    ) {
        guard MessageListScrollPolicy.shouldScrollToBottomForComposer(
            trigger: trigger,
            actionsTargetThisList: actionsTargetThisList,
            isAtBottom: isAtBottom,
            isViewportAtBottom: viewportMonitor.isAtBottom,
            isLandingInFlight: isLandingInFlight,
            userScrolledUpSinceComposerFocus: userScrolledUpSinceComposerFocus
        ) else {
            return
        }
        switch trigger {
        case .focusGained, .replyTargetSelected, .typing:
            userScrolledUpSinceComposerFocus = false
        case .keyboardShown:
            break
        }
        scrollToBottom(
            on: proxy,
            privatePeer: privatePeer,
            onlyWhenScrollable: true,
            checkpointsMs: [60, 180, 340]
        )
    }

    func keepBottomPinnedAfterViewportResize(
        on proxy: ScrollViewProxy,
        privatePeer: PeerID?,
        didShrink: Bool
    ) {
        let isFocusedForThisList = actionsTargetThisList && isTextFieldFocused.wrappedValue
        guard MessageListScrollPolicy.shouldPinBottomOnViewportResize(
            wasAtBottom: isAtBottom,
            isComposerFocusedForThisList: isFocusedForThisList,
            didViewportShrink: didShrink,
            isLandingInFlight: isLandingInFlight,
            userScrolledUpSinceComposerFocus: userScrolledUpSinceComposerFocus
        ) else {
            return
        }
        scrollToBottom(
            on: proxy,
            privatePeer: privatePeer,
            onlyWhenScrollable: true,
            checkpointsMs: [50, 180, 340]
        )
    }

    func scrollToBottom(
        on proxy: ScrollViewProxy,
        privatePeer: PeerID?,
        onlyWhenScrollable: Bool = false,
        checkpointsMs: [UInt64] = [60, 200]
    ) {
        // A follow-scroll or landing still pending has nothing left to do.
        cancelFollowScroll()
        cancelLanding()
        userInterruptedLanding = false
        userScrolledUpSinceComposerFocus = false
        let expectedContextKey = liveContextKey(privatePeer)
        let currentMessages = liveMessages(privatePeer)
        isAtBottom = true
        unseenCount = 0
        let effectiveWindow = effectiveWindowCount(
            for: privatePeer,
            contextKey: expectedContextKey,
            messages: currentMessages
        )
        if effectiveWindow != liveWindowCount(privatePeer) {
            setWindowCount(effectiveWindow, privatePeer)
        }
        timelineMark = MessageListScrollPolicy.TimelineMark(
            contextKey: expectedContextKey,
            messages: currentMessages,
            windowCount: effectiveWindow
        )
        guard newestRowID(for: privatePeer) != nil else { return }

        let canScrollImmediately = !onlyWhenScrollable || viewportMonitor.hasScrollableOverflow != false
        if canScrollImmediately {
            performLandingScroll(target: .bottom, contextKey: expectedContextKey, privatePeer: privatePeer, proxy: proxy)
        }

        isLandingInFlight = true
        nonisolated(unsafe) let scrollProxy = proxy
        landingTask = Task { @MainActor in
            var previousMs: UInt64 = 0
            for checkpointMs in checkpointsMs {
                let deltaMs = checkpointMs - previousMs
                previousMs = checkpointMs
                try? await Task.sleep(nanoseconds: deltaMs * 1_000_000)
                guard !Task.isCancelled,
                      !userInterruptedLanding,
                      liveContextKey(privatePeer) == expectedContextKey else {
                    isLandingInFlight = false
                    return
                }
                if onlyWhenScrollable && viewportMonitor.hasScrollableOverflow == false {
                    continue
                }
                let newest = newestRowID(for: privatePeer)
                if MessageListScrollPolicy.needsBottomLanding(
                    newestRowID: newest,
                    bottomRowID: bottomRowID,
                    isBottomSentinelVisible: isBottomSentinelVisible,
                    isViewportAtBottom: viewportMonitor.isAtBottom
                ) {
                    performLandingScroll(target: .bottom, contextKey: expectedContextKey, privatePeer: privatePeer, proxy: scrollProxy)
                }
            }
            guard !Task.isCancelled,
                  liveContextKey(privatePeer) == expectedContextKey else {
                isLandingInFlight = false
                return
            }
            isLandingInFlight = false
            bottomSettledContextKey = expectedContextKey
            isAtBottom = viewportMonitor.isAtBottom ?? isBottomSentinelVisible
            if isAtBottom, let newest = newestRowID(for: privatePeer) {
                bottomRowID = newest
            }
        }
    }

    /// Lands the list on the first unread divider (for DMs/groups with unread
    /// messages) or at the bottom (when all read or on public channels),
    /// retrying across sheet presentation and `LazyVStack` measurement passes
    /// until the target lands or the user interacts.
    func land(on proxy: ScrollViewProxy, privatePeer: PeerID?) {
        cancelFollowScroll()
        cancelLanding()

        let expectedContextKey = liveContextKey(privatePeer)
        let currentMessages = liveMessages(privatePeer)
        let unreadBoundary = currentUnreadBoundary(
            for: privatePeer,
            contextKey: expectedContextKey,
            messages: currentMessages
        )
        let target = MessageListScrollPolicy.landingTarget(
            isPrivate: privatePeer != nil,
            unreadBoundary: unreadBoundary
        )

        if case .unreadDivider(let anchorMessageID) = target {
            let currentWindow = liveWindowCount(privatePeer)
            let neededWindow = MessageListScrollPolicy.windowCountIncludingMessage(
                current: currentWindow,
                messageID: anchorMessageID,
                in: currentMessages
            )
            if neededWindow > currentWindow {
                setWindowCount(neededWindow, privatePeer)
            }
        }

        userInterruptedLanding = false
        userScrolledUpSinceComposerFocus = false
        bottomRowID = nil
        isBottomSentinelVisible = false
        isUnreadDividerVisible = false
        bottomSettledContextKey = nil
        isAtBottom = (target == .bottom)
        unseenCount = 0
        let effectiveWindow = effectiveWindowCount(
            for: privatePeer,
            contextKey: expectedContextKey,
            messages: currentMessages
        )
        if effectiveWindow != liveWindowCount(privatePeer) {
            setWindowCount(effectiveWindow, privatePeer)
        }
        timelineMark = MessageListScrollPolicy.TimelineMark(
            contextKey: expectedContextKey,
            messages: currentMessages,
            windowCount: effectiveWindow
        )

        guard newestRowID(for: privatePeer) != nil else {
            bottomSettledContextKey = expectedContextKey
            return
        }

        isLandingInFlight = true
        performLandingScroll(target: target, contextKey: expectedContextKey, privatePeer: privatePeer, proxy: proxy)

        nonisolated(unsafe) let scrollProxy = proxy
        landingTask = Task { @MainActor in
            let checkpointsMs: [UInt64] = [60, 180, 380]
            var previousMs: UInt64 = 0
            for checkpointMs in checkpointsMs {
                let deltaMs = checkpointMs - previousMs
                previousMs = checkpointMs
                try? await Task.sleep(nanoseconds: deltaMs * 1_000_000)
                guard !Task.isCancelled,
                      !userInterruptedLanding,
                      liveContextKey(privatePeer) == expectedContextKey else {
                    isLandingInFlight = false
                    return
                }

                let liveMsgs = liveMessages(privatePeer)
                let liveUnread = currentUnreadBoundary(
                    for: privatePeer,
                    contextKey: expectedContextKey,
                    messages: liveMsgs
                )
                let liveTarget = MessageListScrollPolicy.landingTarget(
                    isPrivate: privatePeer != nil,
                    unreadBoundary: liveUnread
                )

                switch liveTarget {
                case .bottom:
                    let newest = newestRowID(for: privatePeer)
                    if MessageListScrollPolicy.needsBottomLanding(
                        newestRowID: newest,
                        bottomRowID: bottomRowID,
                        isBottomSentinelVisible: isBottomSentinelVisible,
                        isViewportAtBottom: viewportMonitor.isAtBottom
                    ) {
                        performLandingScroll(target: .bottom, contextKey: expectedContextKey, privatePeer: privatePeer, proxy: scrollProxy)
                    }
                case .unreadDivider:
                    if !isUnreadDividerVisible {
                        performLandingScroll(target: liveTarget, contextKey: expectedContextKey, privatePeer: privatePeer, proxy: scrollProxy)
                    }
                }
            }

            guard !Task.isCancelled,
                  !userInterruptedLanding,
                  liveContextKey(privatePeer) == expectedContextKey else {
                isLandingInFlight = false
                return
            }

            isLandingInFlight = false
            bottomSettledContextKey = expectedContextKey

            isAtBottom = viewportMonitor.isAtBottom ?? isBottomSentinelVisible
            if isAtBottom, let newest = newestRowID(for: privatePeer) {
                bottomRowID = newest
            }
        }
    }

    /// Row ID of the newest message that has a row (whitespace-only
    /// messages and consumed reaction control messages render none).
    func newestRowID(for privatePeer: PeerID?) -> String? {
        let messages = liveMessages(privatePeer)
        let contextKey = liveContextKey(privatePeer)
        let consumed = reactionCache.summary(
            contextKey: contextKey,
            messages: messages,
            isCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
        ).consumedControlMessageIDs
        guard let newest = MessageListScrollPolicy.newestRenderedMessage(
            in: messages,
            consumedControlMessageIDs: consumed
        ) else {
            return nil
        }
        return "\(contextKey)|\(newest.id)"
    }

    /// Handles any change to the shown timeline: an append, a late message
    /// inserted mid-timeline, an eviction at the cap, or a removal. A channel
    /// or DM switch does not arrive here: `.id(contextKey)` rebuilds the list,
    /// and its onAppear lands it.
    func onTimelineChange(_ signature: TimelineSignature, proxy: ScrollViewProxy) {
        // The deprecated onChange runs the previous render's closure, so the
        // timeline comes from the new value rather than `self.privatePeer`.
        let privatePeer = signature.privatePeer
        let contextKey = signature.contextKey
        let messages = liveMessages(privatePeer)

        // No mark in this context means the timeline was swapped wholesale:
        // nothing is booked as "new", the list lands instead.
        let mark = contextMark(for: contextKey)
        let consumedControlMessageIDs = reactionCache.summary(
            contextKey: contextKey,
            messages: messages,
            isCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
        ).consumedControlMessageIDs
        let appended = mark.map {
            MessageListScrollPolicy.appended(
                since: $0,
                in: messages,
                consumedControlMessageIDs: consumedControlMessageIDs
            )
        } ?? MessageListScrollPolicy.Appended()
        let storedWindowCount = liveWindowCount(privatePeer)
        let unreadAnchorID = currentUnreadBoundary(
            for: privatePeer,
            contextKey: contextKey,
            messages: messages
        )?.firstUnreadMessageID
        let currentWindowCount = MessageListScrollPolicy.windowCountIncludingMessage(
            current: storedWindowCount,
            messageID: unreadAnchorID,
            in: messages
        )
        let newestIsOwn = MessageListScrollPolicy.newestRenderedMessage(
            in: messages,
            consumedControlMessageIDs: consumedControlMessageIDs
        ).map { conversationUIModel.isSentByCurrentUser($0) } ?? false
        let hasNewOwnMessage = newestIsOwn && appended.rendered > 0
        if scenePhase != .active {
            didReceiveTimelineChangeWhileInactive = true
        }
        let reaction = MessageListScrollPolicy.reaction(
            mark: mark,
            messages: messages,
            newestIsOwn: newestIsOwn,
            appendedCount: appended.total,
            renderedAppendedCount: appended.rendered,
            windowCount: currentWindowCount,
            isAtBottom: isAtBottom
        )

        if reaction == .land {
            land(on: proxy, privatePeer: privatePeer)
            return
        }

        // Sending a new message in this DM means the user has caught up;
        // clear the session unread divider and jump immediately to the bottom.
        if hasNewOwnMessage {
            onClearUnreadAnchor?(privatePeer)
        }

        // Record the window this render kept: for a scrolled-up reader,
        // preserve `mark`'s first row against `storedWindowCount` before
        // applying any active unread-boundary floor so incoming traffic does
        // not double-count `appended.total`. A follow keeps it too: rows
        // changing above the viewport in the same update as the scroll make
        // SwiftUI hold its position instead.
        let keptWindowCount = MessageListScrollPolicy.renderedWindowCount(
            storedCount: storedWindowCount,
            unreadAnchorMessageID: hasNewOwnMessage ? nil : unreadAnchorID,
            isAtBottom: isAtBottom,
            mark: mark,
            appendedCount: appended.total,
            in: messages
        )
        if keptWindowCount != storedWindowCount {
            setWindowCount(keptWindowCount, privatePeer)
        }
        timelineMark = MessageListScrollPolicy.TimelineMark(contextKey: contextKey, messages: messages, windowCount: keptWindowCount)

        switch reaction {
        case .keepPosition:
            unseenCount += appended.unseen
        case .follow:
            // Ensure we consider ourselves at bottom for subsequent messages
            isAtBottom = true
            unseenCount = 0
            if hasNewOwnMessage {
                scrollToBottom(on: proxy, privatePeer: privatePeer)
            } else {
                followToBottom(privatePeer: privatePeer, proxy: proxy)
            }
        case .hold:
            if messages.isEmpty {
                // Timeline emptied (e.g. /clear): nothing below to jump to.
                unseenCount = 0
            }
        case .land:
            break
        }
    }

    /// Scrolls to the newest row, at most once per throttle interval. A
    /// throttled scroll decides when its timer fires: the timer is held back
    /// while a drag is tracking, so by then the reader may have scrolled
    /// away or switched timelines, and newer rows may have landed.
    func followToBottom(privatePeer: PeerID?, proxy: ScrollViewProxy) {
        let now = Date()
        if now.timeIntervalSince(lastScrollTime) > TransportConfig.uiScrollThrottleSeconds {
            // Immediate scroll if enough time has passed
            scrollToNewestRow(privatePeer: privatePeer, proxy: proxy, at: now)
            return
        }
        // Schedule a delayed scroll
        let scheduledContextKey = liveContextKey(privatePeer)
        nonisolated(unsafe) let scrollProxy = proxy
        scrollThrottleTimer?.invalidate()
        scrollThrottleTimer = Timer.scheduledTimer(withTimeInterval: TransportConfig.uiScrollThrottleSeconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard MessageListScrollPolicy.shouldRunDeferredFollowScroll(
                    isAtBottom: isAtBottom,
                    scheduledContextKey: scheduledContextKey,
                    currentContextKey: liveContextKey(privatePeer)
                ) else { return }
                scrollToNewestRow(privatePeer: privatePeer, proxy: scrollProxy, at: Date())
            }
        }
    }

    func scrollToNewestRow(privatePeer: PeerID?, proxy: ScrollViewProxy, at date: Date) {
        lastScrollTime = date
        let currentContextKey = liveContextKey(privatePeer)
        guard newestRowID(for: privatePeer) != nil else { return }
        proxy.scrollTo(Self.bottomAnchorID(for: currentContextKey), anchor: .bottom)
    }

    /// Drops a follow-scroll still waiting on the throttle.
    func cancelFollowScroll() {
        guard let timer = scrollThrottleTimer else { return }
        timer.invalidate()
        scrollThrottleTimer = nil
    }

    func jumpToMessage(id targetID: String, proxy: ScrollViewProxy) {
        let all = liveMessages(privatePeer)
        guard let index = all.firstIndex(where: { $0.id == targetID }) else { return }
        let neededCount = all.count - index + 5
        if neededCount > liveWindowCount(privatePeer) {
            setWindowCount(neededCount, privatePeer)
            timelineMark = contextMark(for: liveContextKey(privatePeer))?.withWindowCount(neededCount, in: all)
        }
        handleUserInterruptedLanding()
        cancelFollowScroll()
        let rowID = "\(liveContextKey(privatePeer))|\(targetID)"
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(rowID, anchor: .center)
            }
        }
    }

    func jumpToQuotedMessage(
        sender: String,
        snippet: String,
        beforeMessageID: String,
        proxy: ScrollViewProxy
    ) {
        let all = liveMessages(privatePeer)
        let searchLimit = all.firstIndex(where: { $0.id == beforeMessageID }) ?? all.count
        let prefix = all.prefix(searchLimit)
        guard let match = prefix.last(where: { candidate in
            guard candidate.sender != "system",
                  MessageInteractionCodec.parseReaction(from: candidate.content) == nil else {
                return false
            }
            return candidate.sender.caseInsensitiveCompare(sender) == .orderedSame
                && MessageInteractionCodec.matchesQuotedSnippet(snippet, in: candidate.content)
        }) else { return }

        quoteHighlightTask?.cancel()
        quoteHighlightMessageID = match.id
        jumpToMessage(id: match.id, proxy: proxy)
        quoteHighlightTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            if quoteHighlightMessageID == match.id {
                quoteHighlightMessageID = nil
            }
        }
    }
}

/// Zero-size isolated observer that translates composer focus, reply selection,
/// live draft typing, and iOS keyboard appearance into bottom-scroll requests
/// without causing `MessageListContentView.body` to subscribe to keystrokes.
@MainActor
struct ComposerScrollObserver: View {
    let draftModel: ComposerDraftModel?
    var isTextFieldFocused: FocusState<Bool>.Binding
    let isActiveTarget: Bool
    let onComposerTrigger: (MessageListScrollPolicy.ComposerScrollTrigger) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: isTextFieldFocused.wrappedValue) { wasFocused, nowFocused in
                guard isActiveTarget, !wasFocused, nowFocused else { return }
                onComposerTrigger(.focusGained)
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                guard isActiveTarget, isTextFieldFocused.wrappedValue else { return }
                onComposerTrigger(.keyboardShown)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                guard isActiveTarget, isTextFieldFocused.wrappedValue else { return }
                onComposerTrigger(.keyboardShown)
            }
            #endif
            .background {
                if let draftModel {
                    ComposerDraftScrollObserver(
                        draftModel: draftModel,
                        isActiveTarget: isActiveTarget,
                        onComposerTrigger: onComposerTrigger
                    )
                }
            }
    }
}

@MainActor
private struct ComposerDraftScrollObserver: View {
    let draftModel: ComposerDraftModel
    let isActiveTarget: Bool
    let onComposerTrigger: (MessageListScrollPolicy.ComposerScrollTrigger) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: draftModel.messageText) { oldText, newText in
                guard isActiveTarget, !newText.isEmpty, newText != oldText else { return }
                onComposerTrigger(.typing)
            }
            .onChange(of: draftModel.replyTarget) { oldTarget, newTarget in
                guard isActiveTarget, newTarget != nil, newTarget != oldTarget else { return }
                onComposerTrigger(.replyTargetSelected)
            }
    }
}
