import BitFoundation
import SwiftUI


struct MessageRowView: View, Equatable {
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    let message: BitchatMessage
    let privatePeer: PeerID?
    let reactions: [AggregatedReaction]
    /// Whether the message that this reply quotes is in the timeline
    /// (`QuotedReplyVerifier`).
    let isQuoteVerified: Bool
    let isHighlighted: Bool
    let groupPosition: MessageGroupPosition
    /// True when the active composer targets this list. In split layout with a
    /// DM open beside `#mesh` or a Place chat, this is `false` on the public
    /// pane so Reply, React, Mention, Hug, and Slap cannot misroute into the DM.
    let actionsTargetThisList: Bool
    let isSplitLayout: Bool
    let conversationTarget: ConversationTarget?
    @Binding var showSidebar: Bool
    let onInsertMention: (String) -> Void
    let onReply: (MessageReplyTarget) -> Void
    let onReact: (String) -> Void
    let onTapQuote: (String, String) -> Void

    init(
        message: BitchatMessage,
        privatePeer: PeerID?,
        reactions: [AggregatedReaction],
        isQuoteVerified: Bool = false,
        isHighlighted: Bool,
        groupPosition: MessageGroupPosition = .standalone,
        actionsTargetThisList: Bool = true,
        isSplitLayout: Bool = false,
        conversationTarget: ConversationTarget? = nil,
        showSidebar: Binding<Bool>,
        onInsertMention: @escaping (String) -> Void,
        onReply: @escaping (MessageReplyTarget) -> Void,
        onReact: @escaping (String) -> Void,
        onTapQuote: @escaping (String, String) -> Void
    ) {
        self.message = message
        self.privatePeer = privatePeer
        self.reactions = reactions
        self.isQuoteVerified = isQuoteVerified
        self.isHighlighted = isHighlighted
        self.groupPosition = groupPosition
        self.actionsTargetThisList = actionsTargetThisList
        self.isSplitLayout = isSplitLayout
        self.conversationTarget = conversationTarget
        self._showSidebar = showSidebar
        self.onInsertMention = onInsertMention
        self.onReply = onReply
        self.onReact = onReact
        self.onTapQuote = onTapQuote
    }

    nonisolated static func showsMentionAndDMActions(privatePeer: PeerID?) -> Bool {
        privatePeer == nil || privatePeer?.isGroup == true
    }

    nonisolated static func showsComposerTargetedActions(
        isRegularMessage: Bool,
        actionsTargetThisList: Bool
    ) -> Bool {
        isRegularMessage && actionsTargetThisList
    }

    nonisolated static func showsPeerComposerActions(
        showsUserActions: Bool,
        actionsTargetThisList: Bool
    ) -> Bool {
        showsUserActions && actionsTargetThisList
    }

    /// Returns the text eligible for clipboard copy, suppressing raw
    /// `[bitchat-media:v1:...]` markers so encryption keys never reach the
    /// system clipboard.
    nonisolated static func copyableText(for message: BitchatMessage) -> String? {
        let candidate = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EncryptedRemoteMedia.parseMarker(from: candidate) == nil,
              !trimmed.hasPrefix(EncryptedRemoteMedia.markerPrefix) else {
            return nil
        }
        return candidate
    }

    nonisolated static func == (lhs: MessageRowView, rhs: MessageRowView) -> Bool {
        lhs.message == rhs.message
            && lhs.privatePeer == rhs.privatePeer
            && lhs.reactions == rhs.reactions
            && lhs.isQuoteVerified == rhs.isQuoteVerified
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.groupPosition == rhs.groupPosition
            && lhs.actionsTargetThisList == rhs.actionsTargetThisList
            && lhs.isSplitLayout == rhs.isSplitLayout
            && lhs.conversationTarget == rhs.conversationTarget
    }

    var body: some View {
        rowContent
            // A grouped Liquid Glass row can hide its sender header and its
            // time. An invisible element reads them, as the header did, so
            // VoiceOver still says who wrote the row and when. It sits in the
            // background: the text, links and buttons stay as they are.
            .background { hiddenMetadataAccessibilityElement }
            // Archived echoes ("heard here earlier") render dimmed: real
            // history, visually distinct from the live conversation.
            .opacity(message.isArchivedEcho ? 0.55 : 1)
            .contentShape(Rectangle())
            .contextMenu {
                let isRegularMessage = message.sender != "system"
                let showsUserActions = isRegularMessage && !conversationUIModel.isSentByCurrentUser(message)
                let allowComposerActions = Self.showsComposerTargetedActions(
                    isRegularMessage: isRegularMessage,
                    actionsTargetThisList: actionsTargetThisList
                )
                let allowPeerComposerActions = Self.showsPeerComposerActions(
                    showsUserActions: showsUserActions,
                    actionsTargetThisList: actionsTargetThisList
                )
                if allowComposerActions {
                    Button {
                        onReply(
                            MessageReplyTarget(
                                messageID: message.id,
                                sender: message.sender,
                                content: message.content
                            )
                        )
                    } label: {
                        Label(
                            String(localized: "content.actions.reply", defaultValue: "Reply", comment: "Context menu action to quote-reply to a message"),
                            systemImage: "arrowshape.turn.up.left"
                        )
                    }

                    Menu {
                        ForEach(MessageInteractionCodec.quickReactionPalette, id: \.self) { emoji in
                            Button(emoji) {
                                onReact(emoji)
                            }
                        }
                    } label: {
                        Label(
                            String(localized: "content.actions.react", defaultValue: "React", comment: "Context menu submenu to add an emoji reaction to a message"),
                            systemImage: "face.smiling"
                        )
                    }
                }
                if showsUserActions {
                    // Mention and DM are redundant inside a 1:1 conversation,
                    // where mentioning the only other participant is noise and
                    // "DM" would reopen the current chat; keep both in public
                    // channels and multi-party private groups.
                    if Self.showsMentionAndDMActions(privatePeer: privatePeer) {
                        if allowPeerComposerActions {
                            Button(String(localized: "content.actions.mention")) {
                                onInsertMention(message.sender)
                            }
                        }
                        if let peerID = message.senderPeerID {
                            Button(String(localized: "content.actions.direct_message")) {
                                appEnvironmentModels.require("MessageRowView.directMessage")?.privateConversationModel.openConversation(for: peerID)
                                if !isSplitLayout {
                                    withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                                        showSidebar = true
                                    }
                                }
                            }
                        }
                    }
                    if allowPeerComposerActions {
                        Button(String(localized: "content.actions.hug")) {
                            conversationUIModel.sendHug(to: message.sender)
                        }
                        Button(String(localized: "content.actions.slap")) {
                            conversationUIModel.sendSlap(to: message.sender)
                        }
                    }
                }
                if let copyText = Self.copyableText(for: message) {
                    Button(String(localized: "content.message.copy")) {
                        ClipboardHelper.copy(copyText)
                    }
                }
                if isResendableFailedMessage(message) {
                    Button(String(localized: "content.actions.resend")) {
                        conversationUIModel.resendFailedPrivateMessage(message)
                    }
                }
                if showsUserActions {
                    Button(String(localized: "content.actions.block"), role: .destructive) {
                        conversationUIModel.block(
                            peerID: message.senderPeerID,
                            displayName: message.sender,
                            from: conversationTarget
                        )
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, theme.usesGlassChrome ? (groupPosition.isFirstInGroup ? 4 : 1) : 2)
            .padding(.bottom, theme.usesGlassChrome ? (groupPosition.isLastInGroup ? 4 : 1) : 2)
    }

    @ViewBuilder
    private var rowContent: some View {
        if message.sender == "system" {
            if theme.usesGlassChrome {
                Text(verbatim: message.content)
                    .bitchatFont(size: 12, weight: .medium)
                    .foregroundColor(palette.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            } else {
                Text(conversationUIModel.formatMessage(message, colorScheme: colorScheme, theme: theme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if EncryptedRemoteMedia.allowsRendering(message: message, privatePeer: privatePeer),
                  let remoteMedia = EncryptedRemoteMedia.parseMarker(from: message.content) {
            let isFromMe = conversationUIModel.isSentByCurrentUser(message)
            VStack(alignment: theme.usesGlassChrome && isFromMe ? .trailing : .leading, spacing: 4) {
                EncryptedRemoteMediaMessageView(
                    message: message,
                    descriptor: remoteMedia,
                    privatePeer: privatePeer,
                    groupPosition: groupPosition
                )
                if !reactions.isEmpty {
                    MessageReactionChipsView(reactions: reactions, onToggleReaction: onReact)
                }
            }
            .padding(.vertical, isHighlighted ? 4 : 0)
            .padding(.horizontal, isHighlighted ? 6 : 0)
            .background(
                isHighlighted
                    ? RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.accent.opacity(0.16))
                    : nil
            )
        } else if let media = conversationUIModel.mediaAttachment(for: message) {
            let isFromMe = conversationUIModel.isMediaMessageFromCurrentUser(message)
            VStack(alignment: theme.usesGlassChrome && isFromMe ? .trailing : .leading, spacing: 4) {
                MediaMessageView(
                    message: message,
                    media: media,
                    privatePeer: privatePeer,
                    groupPosition: groupPosition
                )
                if !reactions.isEmpty {
                    MessageReactionChipsView(reactions: reactions, onToggleReaction: onReact)
                }
            }
            .padding(.vertical, isHighlighted ? 4 : 0)
            .padding(.horizontal, isHighlighted ? 6 : 0)
            .background(
                isHighlighted
                    ? RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.accent.opacity(0.16))
                    : nil
            )
        } else {
            TextMessageView(
                message: message,
                privatePeer: privatePeer,
                reactions: reactions,
                isQuoteVerified: isQuoteVerified,
                isHighlighted: isHighlighted,
                groupPosition: groupPosition,
                onToggleReaction: onReact,
                onTapQuote: onTapQuote
            )
            .equatable()
        }
    }

    /// What this row hides on screen, for VoiceOver (see
    /// `MessageGroupingPolicy.hiddenMetadataAccessibilityLabel`). Nil for
    /// Matrix rows, which always show the sender and the time inline.
    private var hiddenMetadataAccessibilityLabel: String? {
        guard theme.usesGlassChrome, message.sender != "system" else { return nil }
        return MessageGroupingPolicy.hiddenMetadataAccessibilityLabel(
            sender: message.sender,
            timestamp: message.formattedTimestamp,
            isSelf: conversationUIModel.isSentByCurrentUser(message),
            isOneToOneDM: privatePeer.map { !$0.isGroup } ?? false,
            groupPosition: groupPosition
        )
    }

    @ViewBuilder
    private var hiddenMetadataAccessibilityElement: some View {
        if let label = hiddenMetadataAccessibilityLabel {
            Color.clear
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityAddTraits(.isStaticText)
        }
    }

    /// A failed private text message of our own can be resent through the
    /// normal send path (the context menu removes the failed original and
    /// re-submits its content).
    private func isResendableFailedMessage(_ message: BitchatMessage) -> Bool {
        guard message.isPrivate,
              conversationUIModel.isSentByCurrentUser(message),
              conversationUIModel.mediaAttachment(for: message) == nil,
              case .failed = message.deliveryStatus
        else { return false }
        return true
    }
}
