//
//  MessageListView.swift
//  bitchat
//
//  Created by Islam on 30/03/2026.
//

import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct MessageDisplayItem: Identifiable {
    let id: String
    let message: BitchatMessage
    let groupPosition: MessageGroupPosition
}

/// What the list's change detection keys on. The count alone stops moving
/// once the store's cap evicts the oldest message on every append, so the IDs
/// at both ends ride along, and the context key makes a switch to another
/// timeline one change even between two empty ones. The DM peer rides along
/// because the deprecated `onChange(of:perform:)` runs the closure from the
/// previous render, whose `privatePeer` is still the old one right after a
/// DM switch.
private struct TimelineSignature: Equatable {
    let privatePeer: PeerID?
    let contextKey: String
    // periphery:ignore - read only via the synthesized Equatable
    // conformance (onChange's comparison), which the indexer cannot
    // attribute.
    let count: Int
    // periphery:ignore - see `count`.
    let firstMessageID: String?
    // periphery:ignore - see `count`.
    let lastMessageID: String?

    init(privatePeer: PeerID?, contextKey: String, messages: [BitchatMessage]) {
        self.privatePeer = privatePeer
        self.contextKey = contextKey
        count = messages.count
        firstMessageID = messages.first?.id
        lastMessageID = messages.last?.id
    }
}

/// Public timeline host: observes only public-channel state so private DM
/// traffic never invalidates the public message list.
struct PublicMessageListView: View {
    @Environment(PublicChatModel.self) private var publicChatModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel

    @Binding var isAtBottom: Bool
    @Binding var windowCountPublic: Int
    @Binding var showSidebar: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var topContentInset: CGFloat = 0
    var bottomContentInset: CGFloat = 0
    var highlightedMessageID: String? = nil
    var jumpRequestID: Int = 0

    var body: some View {
        MessageListContentView(
            privatePeer: nil,
            messages: publicChatModel.messages,
            timelineRevision: publicChatModel.timelineRevision,
            contextKey: publicChatModel.activeChannel.contextKey,
            selectedPublicChannel: locationChannelsModel.selectedChannel,
            topContentInset: topContentInset,
            bottomContentInset: bottomContentInset,
            highlightedMessageID: highlightedMessageID,
            jumpRequestID: jumpRequestID,
            unreadAnchorMessageID: nil,
            landingRequestToken: publicChatModel.landingRequestToken,
            liveMessages: { _ in publicChatModel.messages },
            liveContextKey: { _ in publicChatModel.activeChannel.contextKey },
            liveWindowCount: { _ in windowCountPublic },
            setWindowCount: { count, _ in windowCountPublic = count },
            liveUnreadAnchorMessageID: { _ in nil },
            onClearUnreadAnchor: nil,
            isAtBottom: $isAtBottom,
            showSidebar: $showSidebar,
            isTextFieldFocused: isTextFieldFocused
        )
    }
}

/// Private DM timeline host: observes only `PrivateInboxModel` so public
/// channel messages, location updates, and nearby-note counts never invalidate
/// an open direct-message timeline.
struct PrivateMessageListView: View {
    @Environment(PrivateInboxModel.self) private var privateInboxModel

    let privatePeer: PeerID?
    @Binding var isAtBottom: Bool
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var showSidebar: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var highlightedMessageID: String? = nil
    var jumpRequestID: Int = 0

    var body: some View {
        MessageListContentView(
            privatePeer: privatePeer,
            messages: privateInboxModel.messages(for: privatePeer),
            timelineRevision: privateInboxModel.selectedTimelineRevision,
            contextKey: Self.contextKey(for: privatePeer),
            selectedPublicChannel: nil,
            topContentInset: 0,
            bottomContentInset: 0,
            highlightedMessageID: highlightedMessageID,
            jumpRequestID: jumpRequestID,
            unreadAnchorMessageID: privateInboxModel.unreadAnchorMessageID(for: privatePeer),
            landingRequestToken: privateInboxModel.landingRequestToken,
            liveMessages: { peer in privateInboxModel.messages(for: peer) },
            liveContextKey: { peer in Self.contextKey(for: peer) },
            liveWindowCount: { peer in
                if let peer {
                    return windowCountPrivate[peer] ?? TransportConfig.uiWindowInitialCountPrivate
                }
                return TransportConfig.uiWindowInitialCountPrivate
            },
            setWindowCount: { count, peer in
                if let peer {
                    windowCountPrivate[peer] = count
                }
            },
            liveUnreadAnchorMessageID: { peer in privateInboxModel.unreadAnchorMessageID(for: peer) },
            onClearUnreadAnchor: { peer in privateInboxModel.clearUnreadAnchor(for: peer) },
            isAtBottom: $isAtBottom,
            showSidebar: $showSidebar,
            isTextFieldFocused: isTextFieldFocused
        )
    }

    private static func contextKey(for peer: PeerID?) -> String {
        if let peer {
            return "dm:\(peer)"
        }
        return "dm:none"
    }
}

private struct MessageListContentView: View {
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.composerDraftModel) private var composerDraftModel
    @Environment(\.isSplitLayout) private var isSplitLayout
    @Environment(\.scenePhase) private var scenePhase

    let privatePeer: PeerID?
    let messages: [BitchatMessage]
    /// Monotonic revision token from the owning timeline model. `BitchatMessage`
    /// is a reference type whose `deliveryStatus` is mutated in place by
    /// `ConversationStore`, so status-only changes (sending → sent → delivered
    /// → read) leave `messages` element-by-element pointer-equal; carrying the
    /// revision here prevents SwiftUI from skipping `body` until the next append.
    let timelineRevision: UInt64
    let contextKey: String
    let selectedPublicChannel: ChannelID?
    let topContentInset: CGFloat
    let bottomContentInset: CGFloat
    let highlightedMessageID: String?
    let jumpRequestID: Int
    let unreadAnchorMessageID: String?
    let landingRequestToken: UInt64
    let liveMessages: (PeerID?) -> [BitchatMessage]
    let liveContextKey: (PeerID?) -> String
    let liveWindowCount: (PeerID?) -> Int
    let setWindowCount: (Int, PeerID?) -> Void
    let liveUnreadAnchorMessageID: (PeerID?) -> String?
    let onClearUnreadAnchor: ((PeerID?) -> Void)?

    @Binding var isAtBottom: Bool
    @Binding var showSidebar: Bool

    var isTextFieldFocused: FocusState<Bool>.Binding

    @State private var selectedProfileTarget: MessageSenderProfileTarget?
    @State private var pendingOpenConversationPeerID: PeerID?
    @State private var pendingMentionSender: String?
    @State private var showClearConfirmation = false
    @State private var lastScrollTime: Date = .distantPast
    @State private var scrollThrottleTimer: Timer?
    @State private var unseenCount = 0
    /// The timeline as of the last change this list observed: its newest
    /// message (the next change counts what landed after it) and the
    /// window's first row (kept in place while the reader is scrolled up).
    /// Marks are per context: channel switches swap the timeline wholesale,
    /// so a difference only means "new messages" within one context. Its
    /// context is the one the list has landed in; row callbacks from any
    /// other timeline are ignored.
    @State private var timelineMark: MessageListScrollPolicy.TimelineMark?
    /// Row whose appearance last put the list at the bottom, cleared when it
    /// leaves the screen. Its leaving means the reader scrolled up, even while
    /// a newer row that landed below it has not appeared yet.
    @State private var bottomRowID: String?
    /// Set while an expansion's position-restoring scroll is still queued.
    @State private var isRestoringExpansion = false
    /// Context whose newest row has appeared since the list appeared or
    /// landed in it, i.e. whose scroll to the bottom has landed. Window
    /// expansion waits for it.
    @State private var bottomSettledContextKey: String?
    /// True while the 1pt bottom sentinel at the end of the LazyVStack is visible.
    @State private var isBottomSentinelVisible = false
    /// True while the inline unread divider (when present) is visible.
    @State private var isUnreadDividerVisible = false
    /// Cancellable settling task for initial / notification / jump-to-latest
    /// scroll landing across sheet transitions and LazyVStack layout passes.
    @State private var landingTask: Task<Void, Never>?
    /// True while a landing pass is still settling; prevents `expandWindow`
    /// and transient layout `onDisappear` events from hijacking the scroll.
    @State private var isLandingInFlight = false
    /// Set as soon as the user touches/drags or triggers a manual jump, so
    /// pending landing checkpoints stop immediately and never fight the finger.
    @State private var userInterruptedLanding = false
    /// Set when the reader manually drags while the composer is focused so
    /// passive keyboard/chrome notifications don't snap them back down until
    /// they resume typing, re-focus, or select a new reply target.
    @State private var userScrolledUpSinceComposerFocus = false
    /// Set when messages arrive while `scenePhase != .active` so returning to
    /// the foreground reconciles any `scrollTo` UIKit skipped while backgrounded.
    @State private var didReceiveTimelineChangeWhileInactive = false
    @State private var lastViewportSize: CGSize = .zero
    #if os(iOS)
    @State private var viewportMonitor = ScrollViewportMonitor()
    #endif
    /// Visible height of the scroll viewport, read non-structurally only while
    /// the empty mesh state needs it to center its radar. No GeometryReader
    /// wraps the ScrollView, so the Liquid Glass chrome insets reach it once,
    /// as overlays plus `.contentMargins` (see `ContentView.mainContent`).
    @State private var emptyStateViewportHeight: CGFloat = 0
    @State private var quoteHighlightMessageID: String?
    @State private var quoteHighlightTask: Task<Void, Never>?
    @State private var readReceiptRetryTask: Task<Void, Never>?

    @State private var reactionCache = MessageReactionSummaryCache()
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    var body: some View {
        let _ = timelineRevision
        let currentWindowCount = liveWindowCount(privatePeer)
        let reactionSummary = reactionCache.summary(
            contextKey: contextKey,
            messages: messages,
            isCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
        )
        let activeHighlightID = highlightedMessageID ?? quoteHighlightMessageID
        let unreadBoundary: MessageListScrollPolicy.UnreadBoundary? = privatePeer != nil
            ? MessageListScrollPolicy.resolvedUnreadBoundary(
                preferredMessageID: unreadAnchorMessageID,
                in: messages,
                consumedControlMessageIDs: reactionSummary.consumedControlMessageIDs,
                isSentByCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
            )
            : nil

        // While the reader is scrolled up, preserve the marked first row
        // against stored `currentWindowCount` before applying any active
        // unread-boundary floor, so incoming messages widen the suffix window
        // once rather than double-counting `appendedCount` on top of the
        // already-grown unread floor.
        let renderedWindowCount = MessageListScrollPolicy.renderedWindowCount(
            storedCount: currentWindowCount,
            unreadAnchorMessageID: unreadBoundary?.firstUnreadMessageID,
            isAtBottom: isAtBottom,
            mark: contextMark(for: contextKey),
            appendedCount: 0,
            in: messages
        )
        let windowedSlice = messages.suffix(renderedWindowCount)

        let filteredMessages: [BitchatMessage] = windowedSlice.filter { message in
            message.content.hasNonWhitespaceContent
                && !reactionSummary.consumedControlMessageIDs.contains(message.id)
        }
        let groupPositions = MessageGroupingPolicy.positions(
            for: filteredMessages,
            isSelf: { conversationUIModel.isSentByCurrentUser($0) }
        )
        let messageItems: [MessageDisplayItem] = zip(filteredMessages, groupPositions).map { message, groupPosition in
            MessageDisplayItem(
                id: "\(contextKey)|\(message.id)",
                message: message,
                groupPosition: groupPosition
            )
        }
        let hasEarlierMessages = messages.count > windowedSlice.count
        // Top edge of the rendered window (whitespace-only messages get no
        // row, so they could never report reaching it).
        let firstRowID = messageItems.first?.id
        let bottomAnchorID = Self.bottomAnchorID(for: contextKey)
        let isEmptyPublic = messageItems.isEmpty && privatePeer == nil

        ScrollViewReader { proxy in
            scrollViewport(
                proxy: proxy,
                messageItems: messageItems,
                reactionSummary: reactionSummary,
                activeHighlightID: activeHighlightID,
                unreadBoundary: unreadBoundary,
                firstRowID: firstRowID,
                bottomAnchorID: bottomAnchorID,
                hasEarlierMessages: hasEarlierMessages,
                isEmptyPublic: isEmptyPublic
            )
            .onAppear {
                handleListAppear(proxy: proxy)
                scheduleReadReceiptsOnAppear()
            }
            .onGeometryChange(for: CGSize.self) { geo in
                geo.size
            } action: { newSize in
                let oldSize = lastViewportSize
                lastViewportSize = newSize
                guard oldSize != .zero,
                      newSize.width > 0, newSize.height > 0,
                      abs(oldSize.width - newSize.width) > 0.5 || abs(oldSize.height - newSize.height) > 0.5 else {
                    return
                }
                let didShrink = newSize.height < oldSize.height - 0.5
                keepBottomPinnedAfterViewportResize(on: proxy, privatePeer: privatePeer, didShrink: didShrink)
            }
            .onChange(of: bottomContentInset) { oldInset, newInset in
                guard abs(oldInset - newInset) > 0.5 else { return }
                let didShrink = newInset > oldInset + 0.5
                keepBottomPinnedAfterViewportResize(on: proxy, privatePeer: privatePeer, didShrink: didShrink)
            }
            .background {
                ComposerScrollObserver(
                    draftModel: composerDraftModel,
                    isTextFieldFocused: isTextFieldFocused,
                    isActiveTarget: actionsTargetThisList,
                    onComposerTrigger: { trigger in
                        handleComposerScrollTrigger(trigger, on: proxy, privatePeer: privatePeer)
                    }
                )
            }
            .onChange(of: landingRequestToken) { _, _ in
                land(on: proxy, privatePeer: privatePeer)
            }
            .onChange(of: scenePhase) { _, newPhase in
                handleScenePhaseChange(newPhase, proxy: proxy)
            }
            .onChange(of: TimelineSignature(privatePeer: privatePeer, contextKey: contextKey, messages: messages)) { _, signature in
                onTimelineChange(signature, proxy: proxy)
            }
            .onChange(of: jumpRequestID) {
                if let targetID = highlightedMessageID {
                    jumpToMessage(id: targetID, proxy: proxy)
                }
            }
            .onChange(of: highlightedMessageID) { _, targetID in
                if let targetID {
                    jumpToMessage(id: targetID, proxy: proxy)
                }
            }
            .sheet(item: $selectedProfileTarget, onDismiss: handleProfileSheetDismiss) { target in
                senderProfileSheet(for: target)
            }
            .onDisappear {
                handleListDisappear()
            }
        }
        // Reset UIScrollView state when switching channels or DMs so a deep
        // scroll offset from a populated room never carries over into a
        // shorter or empty timeline on iOS.
        .id(contextKey)
        .environment(\.openURL, OpenURLAction { url in
            guard MessageListExternalURLPolicy.isAllowed(url) else {
                return .discarded
            }
            // Handle in-app bitchat://user and bitchat://geohash links directly
            // in the list that rendered the row, so two mounted lists in split
            // layout never double-handle one tap.
            if url.scheme?.lowercased() == "bitchat" {
                handleOpenURL(url)
                return .handled
            }
            // Intercept custom cashu:/lightning: links created in attributed text
            if let scheme = url.scheme?.lowercased(), scheme == "cashu" || scheme == "lightning" {
                #if os(iOS)
                UIApplication.shared.open(url)
                return .handled
                #else
                // On non-iOS platforms, let the system handle or ignore
                return .systemAction
                #endif
            }
            return .systemAction
        })
    }

    /// True when the active composer targets this list. In book split mode,
    /// when a DM is open beside `#mesh` (or a Place chat), the public list
    /// suppresses `/clear`, mention, hug, and slap so they cannot fire into
    /// the DM.
    private var actionsTargetThisList: Bool {
        if privatePeer != nil { return true }
        return appEnvironmentModels?.privateConversationModel.selectedPeerID == nil
    }

    private var listConversationTarget: ConversationTarget {
        let channel = selectedPublicChannel ?? .mesh
        if let peer = privatePeer {
            return .privateChat(peerID: peer, channel: channel)
        }
        return .publicChannel(channel)
    }

    private func handleProfileSheetDismiss() {
        if let peerToOpen = pendingOpenConversationPeerID {
            pendingOpenConversationPeerID = nil
            appEnvironmentModels.require("MessageListContentView.openConversation")?.privateConversationModel.openConversation(for: peerToOpen)
            if !isSplitLayout {
                withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                    showSidebar = true
                }
            }
        } else if let mentionSender = pendingMentionSender {
            pendingMentionSender = nil
            insertMention(mentionSender)
        }
    }

    private func scrollViewport(
        proxy: ScrollViewProxy,
        messageItems: [MessageDisplayItem],
        reactionSummary: MessageInteractionCodec.ReactionSummary,
        activeHighlightID: String?,
        unreadBoundary: MessageListScrollPolicy.UnreadBoundary?,
        firstRowID: String?,
        bottomAnchorID: String,
        hasEarlierMessages: Bool,
        isEmptyPublic: Bool
    ) -> some View {
        ScrollView {
            Group {
                if isEmptyPublic {
                    publicEmptyState(
                        fillHeight: max(0, emptyStateViewportHeight - topContentInset - bottomContentInset)
                    )
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(messageItems) { item in
                                let message = item.message
                                VStack(alignment: .leading, spacing: 0) {
                                    if let unreadBoundary, message.id == unreadBoundary.firstUnreadMessageID {
                                        unreadMessagesDivider(count: unreadBoundary.unreadCount)
                                            .onAppear {
                                                isUnreadDividerVisible = true
                                            }
                                            .onDisappear {
                                                isUnreadDividerVisible = false
                                            }
                                    }
                                    MessageRowView(
                                        message: message,
                                        deliveryStatus: message.deliveryStatus,
                                        privatePeer: privatePeer,
                                        reactions: reactionSummary.reactionsByMessageID[message.id] ?? [],
                                        isHighlighted: activeHighlightID == message.id,
                                        groupPosition: item.groupPosition,
                                        showSidebar: $showSidebar,
                                        onInsertMention: insertMention,
                                        onReply: { target in
                                            composerDraftModel?.setReplyTarget(target)
                                            isTextFieldFocused.wrappedValue = true
                                        },
                                        onReact: { emoji in
                                            let payload = MessageInteractionCodec.encodeReaction(
                                                emoji: emoji,
                                                toMessageID: MessageInteractionCodec.reactionTargetID(for: message)
                                            )
                                            conversationUIModel.sendMessage(payload)
                                        },
                                        onTapQuote: { quotedSender, quotedSnippet in
                                            jumpToQuotedMessage(
                                                sender: quotedSender,
                                                snippet: quotedSnippet,
                                                beforeMessageID: message.id,
                                                proxy: proxy
                                            )
                                        }
                                    )
                                    .equatable()
                                }
                                .onAppear {
                                    guard isLandedRow(item.id) else { return }
                                    if item.id == newestRowID(for: privatePeer) {
                                        if bottomRowID != item.id {
                                            bottomRowID = item.id
                                        }
                                        if !isLandingInFlight {
                                            isAtBottom = true
                                            unseenCount = 0
                                            if bottomSettledContextKey != contextKey {
                                                bottomSettledContextKey = contextKey
                                            }
                                            returnWindowToInitialSize(for: privatePeer, contextKey: contextKey, messages: messages)
                                        }
                                    }
                                    if item.id == firstRowID, hasEarlierMessages {
                                        expandWindow(
                                            ifNeededFor: message,
                                            allMessages: messages,
                                            privatePeer: privatePeer,
                                            proxy: proxy
                                        )
                                    }
                                }
                                .onDisappear {
                                    guard isLandedRow(item.id) else { return }
                                    if item.id == newestRowID(for: privatePeer) || item.id == bottomRowID {
                                        bottomRowID = nil
                                        if !isLandingInFlight {
                                            isAtBottom = false
                                            cancelFollowScroll()
                                        }
                                    }
                                }
                            }

                            if !messageItems.isEmpty {
                                Color.clear
                                    .frame(height: 1)
                                    .id(bottomAnchorID)
                                    .onAppear {
                                        guard timelineMark?.contextKey == contextKey else { return }
                                        isBottomSentinelVisible = true
                                        if let newest = newestRowID(for: privatePeer), bottomRowID != newest {
                                            bottomRowID = newest
                                        }
                                        if !isLandingInFlight {
                                            isAtBottom = true
                                            unseenCount = 0
                                            if bottomSettledContextKey != contextKey {
                                                bottomSettledContextKey = contextKey
                                            }
                                            returnWindowToInitialSize(for: privatePeer, contextKey: contextKey, messages: messages)
                                        }
                                    }
                                    .onDisappear {
                                        guard timelineMark?.contextKey == contextKey else { return }
                                        isBottomSentinelVisible = false
                                        if !isLandingInFlight {
                                            isAtBottom = false
                                            bottomRowID = nil
                                            cancelFollowScroll()
                                        }
                                    }
                            }
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 2)

                        if privatePeer == nil, showsAmbientFooter(messageItems: messageItems) {
                            MeshEmptyStateView(compact: true)
                                .padding(.horizontal, 12)
                                .padding(.top, 20)
                                .padding(.bottom, 8)
                        }
                    }
                }
            }
            #if os(iOS)
            .background(ScrollViewOffsetClamper(monitor: viewportMonitor))
            #endif
        }
        .modifier(ChatDefaultScrollAnchorModifier())
        .scrollDismissesKeyboard(.interactively)
        .modifier(ScrollChromeInsetsModifier(top: topContentInset, bottom: bottomContentInset))
        .background {
            if isEmptyPublic {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear {
                            if emptyStateViewportHeight != geometry.size.height {
                                emptyStateViewportHeight = geometry.size.height
                            }
                        }
                        .onChange(of: geometry.size.height) { _, newHeight in
                            if emptyStateViewportHeight != newHeight {
                                emptyStateViewportHeight = newHeight
                            }
                        }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !isAtBottom && !messageItems.isEmpty {
                jumpToLatestPill(proxy: proxy)
                    .padding(.bottom, bottomContentInset)
            }
        }
        .onOpenURL { url in
            if url.scheme == "bitchat", url.host == "geohash" {
                handleOpenURL(url)
            }
        }
        .onTapGesture(count: 3) {
            if actionsTargetThisList {
                showClearConfirmation = true
            }
        }
        .alert(
            String(localized: "content.clear.confirm_title"),
            isPresented: $showClearConfirmation
        ) {
            Button(String(localized: "content.clear.confirm_action"), role: .destructive) {
                conversationUIModel.clearCurrentConversation()
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        }
    }

    @ViewBuilder
    private func senderProfileSheet(for target: MessageSenderProfileTarget) -> some View {
        if let models = appEnvironmentModels.require("MessageListContentView.senderProfile") {
            let isCurrentOneToOneDM = privatePeer != nil && privatePeer?.isGroup == false
            ContactDetailSheet(
                peerID: target.peerID,
                conversationPeerID: isCurrentOneToOneDM ? privatePeer : nil,
                fallbackDisplayName: target.fallbackDisplayName,
                isInDirectChat: isCurrentOneToOneDM,
                actions: ContactDetailActions(
                    onDirectMessage: isCurrentOneToOneDM ? nil : {
                        pendingOpenConversationPeerID = target.peerID
                    },
                    onMention: (!isCurrentOneToOneDM && actionsTargetThisList) ? { name in
                        pendingMentionSender = name
                    } : nil,
                    onHug: (!isCurrentOneToOneDM && actionsTargetThisList) ? { name in
                        conversationUIModel.sendHug(to: name)
                    } : nil,
                    onSlap: (!isCurrentOneToOneDM && actionsTargetThisList) ? { name in
                        conversationUIModel.sendSlap(to: name)
                    } : nil,
                    onOpenConversation: { groupPeerID in
                        pendingOpenConversationPeerID = groupPeerID
                    },
                    blockTarget: listConversationTarget
                )
            )
            .installAppEnvironment(models)
        }
    }

    private func handleListAppear(proxy: ScrollViewProxy) {
        #if os(iOS)
        viewportMonitor.onUserInteraction = {
            handleUserInterruptedLanding()
        }
        #endif
        land(on: proxy, privatePeer: privatePeer)
    }

    private func handleListDisappear() {
        cancelLanding()
        cancelFollowScroll()
        quoteHighlightTask?.cancel()
        quoteHighlightTask = nil
        readReceiptRetryTask?.cancel()
        readReceiptRetryTask = nil
        #if os(iOS)
        viewportMonitor.onUserInteraction = nil
        #endif
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase, proxy: ScrollViewProxy) {
        guard newPhase == .active, didReceiveTimelineChangeWhileInactive else { return }
        didReceiveTimelineChangeWhileInactive = false
        let currentContextKey = liveContextKey(privatePeer)
        let currentMessages = liveMessages(privatePeer)
        if privatePeer != nil,
           currentUnreadBoundary(for: privatePeer, contextKey: currentContextKey, messages: currentMessages) != nil {
            land(on: proxy, privatePeer: privatePeer)
        } else if isAtBottom {
            scrollToBottom(on: proxy, privatePeer: privatePeer)
        }
    }

    private func scheduleReadReceiptsOnAppear() {
        readReceiptRetryTask?.cancel()
        readReceiptRetryTask = nil
        guard let peerID = privatePeer,
              let privateConversationModel = appEnvironmentModels.require("MessageListContentView.markMessagesAsRead")?.privateConversationModel else {
            return
        }
        privateConversationModel.markMessagesAsRead(from: peerID)
        guard !peerID.isGroup else { return }
        readReceiptRetryTask = Task { @MainActor in
            let shortNanos = UInt64(TransportConfig.uiReadReceiptRetryShortSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: shortNanos)
            guard !Task.isCancelled,
                  privateConversationModel.selectedPeerID == peerID else { return }
            privateConversationModel.markMessagesAsRead(from: peerID)

            let remainingSeconds = max(
                0,
                TransportConfig.uiReadReceiptRetryLongSeconds - TransportConfig.uiReadReceiptRetryShortSeconds
            )
            try? await Task.sleep(nanoseconds: UInt64(remainingSeconds * 1_000_000_000))
            guard !Task.isCancelled,
                  privateConversationModel.selectedPeerID == peerID else { return }
            privateConversationModel.markMessagesAsRead(from: peerID)
        }
    }
}

private struct MessageSenderProfileTarget: Identifiable {
    let id = UUID()
    let peerID: PeerID
    let fallbackDisplayName: String?
}

private extension MessageListContentView {
    /// Returns the window to its initial size once the reader is back at the
    /// bottom (the newest row has appeared): whatever it grew by while they
    /// were scrolled up, or expanded into history, need not stay rendered,
    /// and dropping rows above the bottom moves nothing on screen. Never in
    /// the same update as a scroll: rows changing above the viewport make
    /// SwiftUI hold its position, and a pending scrollTo never lands.
    func returnWindowToInitialSize(for privatePeer: PeerID?, contextKey: String, messages: [BitchatMessage]) {
        let initialCount = privatePeer == nil
            ? TransportConfig.uiWindowInitialCountPublic
            : TransportConfig.uiWindowInitialCountPrivate
        let unreadBoundary = currentUnreadBoundary(
            for: privatePeer,
            contextKey: contextKey,
            messages: messages
        )
        let targetCount = MessageListScrollPolicy.restingWindowCountAtBottom(
            initialCount: initialCount,
            unreadAnchorMessageID: unreadBoundary?.firstUnreadMessageID,
            in: messages
        )
        guard liveWindowCount(privatePeer) > targetCount else { return }
        setWindowCount(targetCount, privatePeer)
        timelineMark = contextMark(for: contextKey)?.withWindowCount(targetCount, in: messages)
    }

    func effectiveWindowCount(
        for privatePeer: PeerID?,
        contextKey: String,
        messages: [BitchatMessage]
    ) -> Int {
        let unreadBoundary = currentUnreadBoundary(
            for: privatePeer,
            contextKey: contextKey,
            messages: messages
        )
        return MessageListScrollPolicy.windowCountIncludingMessage(
            current: liveWindowCount(privatePeer),
            messageID: unreadBoundary?.firstUnreadMessageID,
            in: messages
        )
    }

    /// The timeline mark, if it was taken in `contextKey`.
    func contextMark(for contextKey: String) -> MessageListScrollPolicy.TimelineMark? {
        guard let timelineMark, timelineMark.contextKey == contextKey else { return nil }
        return timelineMark
    }

    /// Whether a row belongs to the timeline the list has landed in (the
    /// mark's context: on a switch, the rebuilt subtree's onAppear lands the
    /// list before its rows report in).
    func isLandedRow(_ rowID: String) -> Bool {
        guard let landedContextKey = timelineMark?.contextKey else { return false }
        return MessageListScrollPolicy.isRow(rowID, inContext: landedContextKey)
    }

    /// True when the mesh timeline holds nothing but archived echoes and
    /// system lines — no live conversation yet, so the ambient layer still
    /// applies.
    func showsAmbientFooter(messageItems: [MessageDisplayItem]) -> Bool {
        guard case .mesh = selectedPublicChannel,
              !messageItems.isEmpty else { return false }
        return messageItems.allSatisfy { $0.message.isArchivedEcho || $0.message.sender == "system" }
    }

    /// Terminal-styled narration for an empty public timeline: says which
    /// channel this is, that the app is waiting for peers, and where to go
    /// next. Rendered inside the ScrollView; disappears with the first row.
    /// The mesh case fills the visible chat height so its radar can center
    /// in the space below the text.
    func publicEmptyState(fillHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch selectedPublicChannel {
            case .mesh, .none:
                MeshEmptyStateView(
                    fillHeight: max(0, fillHeight - 24)
                )
            case .location(let channel):
                emptyStateLine(
                    String(
                        format: String(localized: "content.empty.location_intro", comment: "First line of an empty geohash timeline naming the channel"),
                        locale: .current,
                        channel.geohash
                    )
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func emptyStateLine(_ text: String) -> some View {
        let formatted = theme.usesGlassChrome ? text : "* \(text)\u{00A0}*"
        return Text(verbatim: formatted)
            .bitchatFont(size: 13)
            .foregroundColor(palette.secondary.opacity(0.9))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Floating pill shown while scrolled up: re-presents the isAtBottom /
    /// unseenCount state the view already tracks, and jumps to the newest
    /// message via the existing scrollToBottom helper.
    func jumpToLatestPill(proxy: ScrollViewProxy) -> some View {
        Button {
            scrollToBottom(on: proxy, privatePeer: privatePeer)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down")
                    .font(.bitchatSystem(size: 11, weight: .semibold))
                if unseenCount > 0 {
                    Text(
                        String(
                            format: String(localized: "content.jump.new_count", comment: "Count of messages that arrived while scrolled up, shown in the jump-to-latest pill"),
                            locale: .current,
                            unseenCount
                        )
                    )
                    .bitchatFont(size: 12, weight: .medium)
                }
            }
            .foregroundColor(palette.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .themedOverlayPanel()
        .padding(.trailing, 12)
        .padding(.bottom, 10)
        .accessibilityLabel(jumpToLatestAccessibilityLabel)
    }

    var jumpToLatestAccessibilityLabel: String {
        let base = String(localized: "content.accessibility.jump_to_latest", comment: "Accessibility label for the jump to latest messages button")
        guard unseenCount > 0 else { return base }
        let count = String(
            format: String(localized: "content.jump.new_count", comment: "Count of messages that arrived while scrolled up, shown in the jump-to-latest pill"),
            locale: .current,
            unseenCount
        )
        return "\(base), \(count)"
    }

    /// Appends an @mention to the composer draft (never overwrites what the
    /// user has already typed) and focuses the input field.
    func insertMention(_ sender: String) {
        composerDraftModel?.insertMention(sender)
        isTextFieldFocused.wrappedValue = true
    }

    static func bottomAnchorID(for contextKey: String) -> String {
        "\(contextKey)|__bottom__"
    }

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
            #if os(iOS)
            if let atBottom = viewportMonitor.isAtBottom {
                isAtBottom = atBottom
            } else {
                isAtBottom = isBottomSentinelVisible
            }
            #else
            isAtBottom = isBottomSentinelVisible
            #endif
        }
    }

    func handleComposerScrollTrigger(
        _ trigger: MessageListScrollPolicy.ComposerScrollTrigger,
        on proxy: ScrollViewProxy,
        privatePeer: PeerID?
    ) {
        #if os(iOS)
        let viewportAtBottom = viewportMonitor.isAtBottom
        #else
        let viewportAtBottom: Bool? = nil
        #endif
        guard MessageListScrollPolicy.shouldScrollToBottomForComposer(
            trigger: trigger,
            actionsTargetThisList: actionsTargetThisList,
            isAtBottom: isAtBottom,
            isViewportAtBottom: viewportAtBottom,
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

        #if os(iOS)
        let canScrollImmediately = !onlyWhenScrollable || viewportMonitor.hasScrollableOverflow != false
        #else
        let canScrollImmediately = true
        #endif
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
                #if os(iOS)
                if onlyWhenScrollable && viewportMonitor.hasScrollableOverflow == false {
                    continue
                }
                let viewportAtBottom = viewportMonitor.isAtBottom
                #else
                let viewportAtBottom: Bool? = nil
                #endif
                let newest = newestRowID(for: privatePeer)
                if MessageListScrollPolicy.needsBottomLanding(
                    newestRowID: newest,
                    bottomRowID: bottomRowID,
                    isBottomSentinelVisible: isBottomSentinelVisible,
                    isViewportAtBottom: viewportAtBottom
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
            #if os(iOS)
            if let atBottom = viewportMonitor.isAtBottom {
                isAtBottom = atBottom
            } else {
                isAtBottom = isBottomSentinelVisible
            }
            #else
            isAtBottom = isBottomSentinelVisible
            #endif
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
                    #if os(iOS)
                    let viewportAtBottom = viewportMonitor.isAtBottom
                    #else
                    let viewportAtBottom: Bool? = nil
                    #endif
                    if MessageListScrollPolicy.needsBottomLanding(
                        newestRowID: newest,
                        bottomRowID: bottomRowID,
                        isBottomSentinelVisible: isBottomSentinelVisible,
                        isViewportAtBottom: viewportAtBottom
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

            #if os(iOS)
            if let atBottom = viewportMonitor.isAtBottom {
                isAtBottom = atBottom
            } else {
                isAtBottom = isBottomSentinelVisible
            }
            #else
            isAtBottom = isBottomSentinelVisible
            #endif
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
private struct ComposerScrollObserver: View {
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
