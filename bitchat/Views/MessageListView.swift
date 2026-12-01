//
//  MessageListView.swift
//  bitchat
//
//  Created by Islam on 30/03/2026.
//

import BitFoundation
import SwiftUI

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
    @Binding var imagePreviewURL: URL?
    @Binding var windowCountPublic: Int
    @Binding var showSidebar: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var topContentInset: CGFloat = 0
    var bottomContentInset: CGFloat = 0
    var highlightedMessageID: String? = nil
    var jumpRequestID: Int = 0

    /// Whether this instance holds the nearby-notes counter active (mesh
    /// public timeline only); balanced against activate/deactivate.
    @State private var holdsNotesCounter = false

    var body: some View {
        MessageListContentView(
            privatePeer: nil,
            messages: publicChatModel.messages,
            contextKey: publicChatModel.activeChannel.contextKey,
            selectedPublicChannel: locationChannelsModel.selectedChannel,
            topContentInset: topContentInset,
            bottomContentInset: bottomContentInset,
            highlightedMessageID: highlightedMessageID,
            jumpRequestID: jumpRequestID,
            liveMessages: { _ in publicChatModel.messages },
            liveContextKey: { _ in publicChatModel.activeChannel.contextKey },
            liveWindowCount: { _ in windowCountPublic },
            setWindowCount: { count, _ in windowCountPublic = count },
            isAtBottom: $isAtBottom,
            imagePreviewURL: $imagePreviewURL,
            showSidebar: $showSidebar,
            isTextFieldFocused: isTextFieldFocused
        )
        .onAppear { updateNotesCounterHold() }
        .onDisappear { releaseNotesCounterHold() }
        .onChange(of: locationChannelsModel.selectedChannel) { updateNotesCounterHold() }
    }

    /// The nearby-notes counter is held whenever the mesh public timeline is
    /// showing — the strip needs a live count before it can decide to exist.
    /// Holding is not subscribing: nothing hits the relays until an explicit
    /// act reveals the counter (tap-to-reveal).
    private func updateNotesCounterHold() {
        let shouldHold = locationChannelsModel.selectedChannel.isMesh
        guard shouldHold != holdsNotesCounter else { return }
        holdsNotesCounter = shouldHold
        if shouldHold {
            NearbyNotesCounter.shared.activate()
        } else {
            NearbyNotesCounter.shared.deactivate()
        }
    }

    private func releaseNotesCounterHold() {
        guard holdsNotesCounter else { return }
        holdsNotesCounter = false
        NearbyNotesCounter.shared.deactivate()
    }
}

/// Private DM timeline host: observes only `PrivateInboxModel` so public
/// channel messages, location updates, and nearby-note counts never invalidate
/// an open direct-message timeline.
struct PrivateMessageListView: View {
    @Environment(PrivateInboxModel.self) private var privateInboxModel

    let privatePeer: PeerID?
    @Binding var isAtBottom: Bool
    @Binding var imagePreviewURL: URL?
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var showSidebar: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var highlightedMessageID: String? = nil
    var jumpRequestID: Int = 0

    var body: some View {
        MessageListContentView(
            privatePeer: privatePeer,
            messages: privateInboxModel.messages(for: privatePeer),
            contextKey: Self.contextKey(for: privatePeer),
            selectedPublicChannel: nil,
            topContentInset: 0,
            bottomContentInset: 0,
            highlightedMessageID: highlightedMessageID,
            jumpRequestID: jumpRequestID,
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
            isAtBottom: $isAtBottom,
            imagePreviewURL: $imagePreviewURL,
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

/// Memoizes and incrementally updates reaction aggregation across renders.
/// Tail appends (including steady-state cap evictions) run in O(1) for
/// non-reaction messages instead of rescanning the entire timeline.
final class MessageReactionSummaryCache {
    private var lastContextKey: String?
    private var lastCount = 0
    private var lastFirstID: String?
    private var lastSecondID: String?
    private var lastTailID: String?
    private var lastTailContentCount = 0

    private var targetIDByShortID: [String: String] = [:]
    private var shortIDsByTargetID: [String: [String]] = [:]
    private var unresolvedTargetShortIDs: Set<String> = []
    private var actorsByTargetAndEmoji: [String: [String: Set<String>]] = [:]
    private var emojiOrderByTarget: [String: [String]] = [:]
    private var reactionsByMessageID: [String: [AggregatedReaction]] = [:]
    private var consumedControlMessageIDs: Set<String> = []
    private var cached: MessageInteractionCodec.ReactionSummary?

    func summary(
        contextKey: String,
        messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> MessageInteractionCodec.ReactionSummary {
        let count = messages.count
        let firstID = messages.first?.id
        let secondID = count >= 2 ? messages[1].id : nil
        let tailID = messages.last?.id
        let tailContentCount = messages.last?.content.utf8.count ?? 0

        // Exact hit: no timeline change at all.
        if let cached,
           lastContextKey == contextKey,
           lastCount == count,
           lastFirstID == firstID,
           lastTailID == tailID,
           lastTailContentCount == tailContentCount {
            return cached
        }

        // Fast incremental path 1: pure tail append(s), same head.
        if lastContextKey == contextKey,
           lastCount > 0,
           count > lastCount,
           firstID == lastFirstID,
           messages[lastCount - 1].id == lastTailID,
           messages[lastCount - 1].content.utf8.count == lastTailContentCount {
            var needsRebuild = false
            for index in lastCount..<count {
                if applyAppendedMessage(messages[index], isCurrentUser: isCurrentUser) {
                    needsRebuild = true
                    break
                }
            }
            if !needsRebuild {
                return publish(
                    contextKey: contextKey,
                    count: count,
                    firstID: firstID,
                    secondID: secondID,
                    tailID: tailID,
                    tailContentCount: tailContentCount
                )
            }
        }

        // Fast incremental path 2: steady-state single eviction from front + single append at tail.
        if lastContextKey == contextKey,
           lastCount >= 2,
           count == lastCount,
           firstID == lastSecondID,
           messages[count - 2].id == lastTailID,
           messages[count - 2].content.utf8.count == lastTailContentCount,
           let evictedID = lastFirstID,
           !consumedControlMessageIDs.contains(evictedID),
           reactionsByMessageID[evictedID] == nil {
            if let evictedKeys = shortIDsByTargetID.removeValue(forKey: evictedID) {
                for evictedShort in evictedKeys where targetIDByShortID[evictedShort] == evictedID {
                    targetIDByShortID.removeValue(forKey: evictedShort)
                }
            }
            if !applyAppendedMessage(messages[count - 1], isCurrentUser: isCurrentUser) {
                return publish(
                    contextKey: contextKey,
                    count: count,
                    firstID: firstID,
                    secondID: secondID,
                    tailID: tailID,
                    tailContentCount: tailContentCount
                )
            }
        }

        // Full rebuild for context switch, cap jump, edit, or deletion.
        rebuild(messages: messages, isCurrentUser: isCurrentUser)
        return publish(
            contextKey: contextKey,
            count: count,
            firstID: firstID,
            secondID: secondID,
            tailID: tailID,
            tailContentCount: tailContentCount
        )
    }

    private func publish(
        contextKey: String,
        count: Int,
        firstID: String?,
        secondID: String?,
        tailID: String?,
        tailContentCount: Int
    ) -> MessageInteractionCodec.ReactionSummary {
        let summary = MessageInteractionCodec.ReactionSummary(
            reactionsByMessageID: reactionsByMessageID,
            consumedControlMessageIDs: consumedControlMessageIDs
        )
        lastContextKey = contextKey
        lastCount = count
        lastFirstID = firstID
        lastSecondID = secondID
        lastTailID = tailID
        lastTailContentCount = tailContentCount
        cached = summary
        return summary
    }

    private func rebuild(
        messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) {
        targetIDByShortID.removeAll(keepingCapacity: true)
        shortIDsByTargetID.removeAll(keepingCapacity: true)
        unresolvedTargetShortIDs.removeAll(keepingCapacity: true)
        actorsByTargetAndEmoji.removeAll(keepingCapacity: true)
        emojiOrderByTarget.removeAll(keepingCapacity: true)
        reactionsByMessageID.removeAll(keepingCapacity: true)
        consumedControlMessageIDs.removeAll(keepingCapacity: true)

        for message in messages where message.sender != "system" {
            if MessageInteractionCodec.parseReaction(from: message.content) == nil {
                let keys = MessageInteractionCodec.targetShortIDKeys(for: message)
                shortIDsByTargetID[message.id] = keys
                for key in keys {
                    targetIDByShortID[key] = message.id
                }
            }
        }
        for message in messages where message.sender != "system" {
            if let parsed = MessageInteractionCodec.parseReaction(from: message.content) {
                applyReaction(parsed, from: message, isCurrentUser: isCurrentUser)
            }
        }
    }

    /// Returns `true` when an appended target message resolves an earlier
    /// out-of-order reaction, signaling the caller to fall back to `rebuild`.
    private func applyAppendedMessage(
        _ message: BitchatMessage,
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> Bool {
        guard message.sender != "system" else { return false }
        if let parsed = MessageInteractionCodec.parseReaction(from: message.content) {
            applyReaction(parsed, from: message, isCurrentUser: isCurrentUser)
            return false
        } else {
            let keys = MessageInteractionCodec.targetShortIDKeys(for: message)
            if keys.contains(where: { unresolvedTargetShortIDs.contains($0) }) {
                return true
            }
            shortIDsByTargetID[message.id] = keys
            for key in keys {
                targetIDByShortID[key] = message.id
            }
            return false
        }
    }

    private func applyReaction(
        _ parsed: ParsedReaction,
        from message: BitchatMessage,
        isCurrentUser: (BitchatMessage) -> Bool
    ) {
        consumedControlMessageIDs.insert(message.id)
        let normalizedShort = parsed.targetShortID.lowercased()
        guard let targetMessageID = targetIDByShortID[normalizedShort] else {
            unresolvedTargetShortIDs.insert(normalizedShort)
            return
        }

        let isMe = isCurrentUser(message)
        let actorKey = isMe ? "__me__" : (message.senderPeerID?.id ?? "name:\(message.sender)")

        var byEmoji = actorsByTargetAndEmoji[targetMessageID, default: [:]]
        var actors = byEmoji[parsed.emoji, default: []]
        if actors.contains(actorKey) {
            actors.remove(actorKey)
        } else {
            actors.insert(actorKey)
            var order = emojiOrderByTarget[targetMessageID, default: []]
            if !order.contains(parsed.emoji) {
                order.append(parsed.emoji)
                emojiOrderByTarget[targetMessageID] = order
            }
        }
        if actors.isEmpty {
            byEmoji.removeValue(forKey: parsed.emoji)
        } else {
            byEmoji[parsed.emoji] = actors
        }
        if byEmoji.isEmpty {
            actorsByTargetAndEmoji.removeValue(forKey: targetMessageID)
            reactionsByMessageID.removeValue(forKey: targetMessageID)
        } else {
            actorsByTargetAndEmoji[targetMessageID] = byEmoji
            let order = emojiOrderByTarget[targetMessageID] ?? Array(byEmoji.keys)
            let items: [AggregatedReaction] = order.compactMap { emoji in
                guard let emojiActors = byEmoji[emoji], !emojiActors.isEmpty else { return nil }
                return AggregatedReaction(
                    emoji: emoji,
                    count: emojiActors.count,
                    includesCurrentUser: emojiActors.contains("__me__")
                )
            }
            if items.isEmpty {
                reactionsByMessageID.removeValue(forKey: targetMessageID)
            } else {
                reactionsByMessageID[targetMessageID] = items
            }
        }
    }
}

private struct MessageListContentView: View {
    private static let allowedGeohashChars = Set("0123456789bcdefghjkmnpqrstuvwxyz")

    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.composerDraftModel) private var composerDraftModel
    @Environment(\.isSplitLayout) private var isSplitLayout

    let privatePeer: PeerID?
    let messages: [BitchatMessage]
    let contextKey: String
    let selectedPublicChannel: ChannelID?
    let topContentInset: CGFloat
    let bottomContentInset: CGFloat
    let highlightedMessageID: String?
    let jumpRequestID: Int
    let liveMessages: (PeerID?) -> [BitchatMessage]
    let liveContextKey: (PeerID?) -> String
    let liveWindowCount: (PeerID?) -> Int
    let setWindowCount: (Int, PeerID?) -> Void

    @Binding var isAtBottom: Bool
    @Binding var imagePreviewURL: URL?
    @Binding var showSidebar: Bool

    var isTextFieldFocused: FocusState<Bool>.Binding

    @State private var selectedProfileTarget: MessageSenderProfileTarget?
    @State private var pendingOpenConversationPeerID: PeerID?
    @State private var pendingMentionSender: String?
    @State private var pendingImagePreviewURL: URL?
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
        let currentWindowCount = liveWindowCount(privatePeer)
        let reactionSummary = reactionCache.summary(
            contextKey: contextKey,
            messages: messages,
            isCurrentUser: { conversationUIModel.isSentByCurrentUser($0) }
        )
        let activeHighlightID = highlightedMessageID ?? quoteHighlightMessageID

        // While the reader is scrolled up, messages landing below the
        // window's first row widen the window in this same render instead of
        // pushing that row out of the top, which would shift what they are
        // reading (onTimelineChange then records the wider window).
        let renderedWindowCount = isAtBottom
            ? currentWindowCount
            : MessageListScrollPolicy.windowCountKeepingFirstRow(
                current: currentWindowCount,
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
        let isEmptyPublic = messageItems.isEmpty && privatePeer == nil

        ScrollViewReader { proxy in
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
                                    MessageRowView(
                                        message: message,
                                        deliveryStatus: message.deliveryStatus,
                                        privatePeer: privatePeer,
                                        reactions: reactionSummary.reactionsByMessageID[message.id] ?? [],
                                        isHighlighted: activeHighlightID == message.id,
                                        groupPosition: item.groupPosition,
                                        imagePreviewURL: $imagePreviewURL,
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
                                    .onAppear {
                                        // Callbacks lag a timeline switch: the new
                                        // rows appear before the old ones disappear,
                                        // each with its own render's view of which row
                                        // was last. Only rows of the timeline the list
                                        // has landed in may move its state, checked
                                        // against live state rather than the render's.
                                        guard isLandedRow(item.id) else { return }
                                        if item.id == newestRowID(for: privatePeer) {
                                            isAtBottom = true
                                            unseenCount = 0
                                            if bottomRowID != item.id {
                                                bottomRowID = item.id
                                            }
                                            if bottomSettledContextKey != contextKey {
                                                bottomSettledContextKey = contextKey
                                            }
                                            returnWindowToInitialSize(for: privatePeer, contextKey: contextKey, messages: messages)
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
                                        // A row of the landed timeline shares this
                                        // closure's peer, so newestRowID is live here.
                                        guard isLandedRow(item.id) else { return }
                                        if item.id == newestRowID(for: privatePeer) || item.id == bottomRowID {
                                            isAtBottom = false
                                            bottomRowID = nil
                                            // Leaving the bottom drops a follow-scroll
                                            // still waiting on the throttle: it would
                                            // yank the reader back down.
                                            cancelFollowScroll()
                                        }
                                    }
                                }
                            }
                            .padding(.top, 8)
                            .padding(.bottom, 2)

                            // Only carried history on screen: the ambient layer (radar,
                            // sightings, live hints) stays visible below it instead of
                            // vanishing the moment echoes exist.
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
                .background(ScrollViewOffsetClamper())
                #endif
            }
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
                // External geohash deep links only; in-app sender/geohash taps
                // are handled directly by the list that drew them in `.openURL`.
                if url.scheme == "bitchat", url.host == "geohash" {
                    handleOpenURL(url)
                }
            }
            .onTapGesture(count: 3) {
                if actionsTargetThisList {
                    showClearConfirmation = true
                }
            }
            .confirmationDialog(
                String(localized: "content.clear.confirm_title"),
                isPresented: $showClearConfirmation,
                titleVisibility: .visible
            ) {
                Button(String(localized: "content.clear.confirm_action"), role: .destructive) {
                    conversationUIModel.clearCurrentConversation()
                }
                Button(String(localized: "common.cancel"), role: .cancel) {}
            }
            .onAppear {
                // Runs before the rows' onAppear: lands the list (and sets the
                // mark the row callbacks are checked against) before any row
                // reports in. Expansion waits until the scroll below has
                // brought the newest row on screen.
                bottomRowID = nil
                bottomSettledContextKey = nil
                scrollToBottom(on: proxy, privatePeer: privatePeer)
            }
            .onGeometryChange(for: CGFloat.self) { geo in
                geo.size.width
            } action: { newWidth in
                // Keep timeline pinned to the bottom across fold/unfold width
                // changes using the live conversation key (never a stale peer).
                guard newWidth > 0, isAtBottom else { return }
                let expectedKey = liveContextKey(privatePeer)
                DispatchQueue.main.async {
                    guard liveContextKey(privatePeer) == expectedKey, isAtBottom else { return }
                    scrollToBottom(on: proxy, privatePeer: privatePeer)
                }
            }
            // The one change handler: a channel or DM switch changes the
            // signature too, so landing in the new timeline happens here,
            // ahead of that update's row callbacks.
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
                            onOpenImagePreview: { url in
                                pendingImagePreviewURL = url
                            },
                            blockTarget: listConversationTarget
                        ),
                        imagePreviewURL: $imagePreviewURL
                    )
                    .installAppEnvironment(models)
                }
            }
            .onAppear {
                // Also check when view appears; cancel pending retries if the
                // user navigates away or backgrounds before they fire.
                readReceiptRetryTask?.cancel()
                readReceiptRetryTask = nil
                if let peerID = privatePeer,
                   let privateConversationModel = appEnvironmentModels.require("MessageListContentView.markMessagesAsRead")?.privateConversationModel {
                    privateConversationModel.markMessagesAsRead(from: peerID)

                    // Group chats have no wire read receipts; local unread was
                    // already cleared synchronously above.
                    if !peerID.isGroup {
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
            }
            .onDisappear {
                cancelFollowScroll()
                quoteHighlightTask?.cancel()
                quoteHighlightTask = nil
                readReceiptRetryTask?.cancel()
                readReceiptRetryTask = nil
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
        } else if let previewURL = pendingImagePreviewURL {
            pendingImagePreviewURL = nil
            imagePreviewURL = previewURL
        }
    }
}

private struct MessageSenderProfileTarget: Identifiable {
    let id = UUID()
    let peerID: PeerID
    let fallbackDisplayName: String?
}

enum MessageListExternalURLPolicy {
    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https"
            || scheme == "http"
            || scheme == "cashu"
            || scheme == "lightning"
            || scheme == "bitchat"
    }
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
        guard liveWindowCount(privatePeer) > initialCount else { return }
        setWindowCount(initialCount, privatePeer)
        timelineMark = contextMark(for: contextKey)?.withWindowCount(initialCount, in: messages)
    }

    /// The timeline mark, if it was taken in `contextKey`.
    func contextMark(for contextKey: String) -> MessageListScrollPolicy.TimelineMark? {
        guard let timelineMark, timelineMark.contextKey == contextKey else { return nil }
        return timelineMark
    }

    /// Whether a row belongs to the timeline the list has landed in (the
    /// mark's context: the change handler lands a switch before the rows of
    /// that update report in).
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

    func expandWindow(ifNeededFor message: BitchatMessage,
                      allMessages: [BitchatMessage],
                      privatePeer: PeerID?,
                      proxy: ScrollViewProxy) {
        let contextKey = liveContextKey(privatePeer)
        guard MessageListScrollPolicy.canExpandWindow(
            isRestoringExpansion: isRestoringExpansion,
            bottomSettledContextKey: bottomSettledContextKey,
            contextKey: contextKey
        ) else { return }

        let current = liveWindowCount(privatePeer)
        let newCount = min(allMessages.count, current + TransportConfig.uiWindowStepCount)
        guard newCount != current else { return }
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
            guard (2...12).contains(gh.count), gh.allSatisfy({ Self.allowedGeohashChars.contains($0) }) else { return }
            models.locationChannelsModel.openLocationChannel(for: gh)

        default:
            return
        }
    }

    func scrollToBottom(on proxy: ScrollViewProxy, privatePeer: PeerID?) {
        // A follow-scroll still pending (possibly for a timeline being left)
        // has nothing left to do.
        cancelFollowScroll()
        isAtBottom = true
        unseenCount = 0
        timelineMark = MessageListScrollPolicy.TimelineMark(
            contextKey: liveContextKey(privatePeer),
            messages: liveMessages(privatePeer),
            windowCount: liveWindowCount(privatePeer)
        )
        if let target = newestRowID(for: privatePeer) {
            proxy.scrollTo(target, anchor: .bottom)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            // Retry only a scroll that has not landed. Once the newest row is
            // on screen the retry would be a no-op, and a no-op scrollTo stays
            // queued until the next layout pass: the reader's next drag.
            if let secondTarget = self.newestRowID(for: privatePeer),
               MessageListScrollPolicy.needsScroll(toNewestRowID: secondTarget, bottomRowID: bottomRowID) {
                proxy.scrollTo(secondTarget, anchor: .bottom)
            }
        }
    }

    /// Lands the list at the newest message of a timeline it was not showing
    /// (a channel or DM switch): nothing about the old timeline's bottom
    /// carries over.
    func land(on proxy: ScrollViewProxy, privatePeer: PeerID?) {
        bottomRowID = nil
        bottomSettledContextKey = nil
        scrollToBottom(on: proxy, privatePeer: privatePeer)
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
    /// inserted mid-timeline, an eviction at the cap, a removal, or a
    /// different timeline altogether (a channel or DM switch).
    func onTimelineChange(_ signature: TimelineSignature, proxy: ScrollViewProxy) {
        // The deprecated onChange runs the previous render's closure, so the
        // timeline comes from the new value rather than `self.privatePeer`.
        let privatePeer = signature.privatePeer
        let contextKey = signature.contextKey
        let messages = liveMessages(privatePeer)

        // No mark in this context means the timeline was swapped wholesale:
        // nothing is booked as "new", the list lands instead.
        let mark = contextMark(for: contextKey)
        let appended = mark.map { MessageListScrollPolicy.appended(since: $0, in: messages) }
            ?? MessageListScrollPolicy.Appended()
        let currentWindowCount = liveWindowCount(privatePeer)
        let reaction = MessageListScrollPolicy.reaction(
            mark: mark,
            messages: messages,
            newestIsOwn: messages.last.map { conversationUIModel.isSentByCurrentUser($0) } ?? false,
            appendedCount: appended.total,
            windowCount: currentWindowCount,
            isAtBottom: isAtBottom
        )

        if reaction == .land {
            land(on: proxy, privatePeer: privatePeer)
            return
        }

        // Record the window this render kept: for a scrolled-up reader,
        // widened over what landed below its first row instead of dropping
        // that row (grown by the appended count if the mark lost track of
        // it). A follow keeps it too: rows changing above the viewport in the
        // same update as the scroll make SwiftUI hold its position instead.
        let keptWindowCount = isAtBottom
            ? currentWindowCount
            : MessageListScrollPolicy.windowCountKeepingFirstRow(
                current: currentWindowCount,
                mark: mark,
                appendedCount: appended.total,
                in: messages
            )
        if keptWindowCount != currentWindowCount {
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
            followToBottom(privatePeer: privatePeer, proxy: proxy)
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
        scrollThrottleTimer?.invalidate()
        scrollThrottleTimer = Timer.scheduledTimer(withTimeInterval: TransportConfig.uiScrollThrottleSeconds, repeats: false) { _ in
            Task { @MainActor in
                guard MessageListScrollPolicy.shouldRunDeferredFollowScroll(
                    isAtBottom: isAtBottom,
                    scheduledContextKey: scheduledContextKey,
                    currentContextKey: liveContextKey(privatePeer)
                ) else { return }
                scrollToNewestRow(privatePeer: privatePeer, proxy: proxy, at: Date())
            }
        }
    }

    func scrollToNewestRow(privatePeer: PeerID?, proxy: ScrollViewProxy, at date: Date) {
        lastScrollTime = date
        if let target = newestRowID(for: privatePeer) {
            proxy.scrollTo(target, anchor: .bottom)
        }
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
        }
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
