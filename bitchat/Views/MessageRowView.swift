import BitFoundation
import SwiftUI


struct MessageRowView: View, Equatable {
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @Environment(\.isSplitLayout) private var isSplitLayout
    @ThemedPalette private var palette

    let message: BitchatMessage
    private let messageIdentity: ObjectIdentifier
    let deliveryStatus: DeliveryStatus
    let privatePeer: PeerID?
    let reactions: [AggregatedReaction]
    let isHighlighted: Bool
    let groupPosition: MessageGroupPosition
    let actionsTargetThisList: Bool
    let blockTarget: ConversationTarget?
    @Binding var showSidebar: Bool
    let onInsertMention: (String) -> Void
    let onReply: (MessageReplyTarget) -> Void
    let onReact: (String) -> Void
    let onTapQuote: (String, String) -> Void

    init(
        message: BitchatMessage,
        deliveryStatus: DeliveryStatus,
        privatePeer: PeerID?,
        reactions: [AggregatedReaction],
        isHighlighted: Bool,
        groupPosition: MessageGroupPosition = .standalone,
        actionsTargetThisList: Bool = true,
        blockTarget: ConversationTarget? = nil,
        showSidebar: Binding<Bool>,
        onInsertMention: @escaping (String) -> Void,
        onReply: @escaping (MessageReplyTarget) -> Void,
        onReact: @escaping (String) -> Void,
        onTapQuote: @escaping (String, String) -> Void
    ) {
        self.message = message
        self.messageIdentity = ObjectIdentifier(message)
        self.deliveryStatus = deliveryStatus
        self.privatePeer = privatePeer
        self.reactions = reactions
        self.isHighlighted = isHighlighted
        self.groupPosition = groupPosition
        self.actionsTargetThisList = actionsTargetThisList
        self.blockTarget = blockTarget
        self._showSidebar = showSidebar
        self.onInsertMention = onInsertMention
        self.onReply = onReply
        self.onReact = onReact
        self.onTapQuote = onTapQuote
    }

    nonisolated static func showsMentionAndDMActions(privatePeer: PeerID?) -> Bool {
        privatePeer == nil || privatePeer?.isGroup == true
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

    nonisolated static func allowsComposerActions(
        privatePeer: PeerID?,
        selectedPrivatePeerID: PeerID?
    ) -> Bool {
        privatePeer != nil || selectedPrivatePeerID == nil
    }

    nonisolated static func == (lhs: MessageRowView, rhs: MessageRowView) -> Bool {
        lhs.messageIdentity == rhs.messageIdentity
            && lhs.deliveryStatus == rhs.deliveryStatus
            && lhs.privatePeer == rhs.privatePeer
            && lhs.reactions == rhs.reactions
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.groupPosition == rhs.groupPosition
            && lhs.actionsTargetThisList == rhs.actionsTargetThisList
            && lhs.blockTarget == rhs.blockTarget
    }

    var body: some View {
        rowContent
            // Archived echoes ("heard here earlier") render dimmed: real
            // history, visually distinct from the live conversation.
            .opacity(message.isArchivedEcho ? 0.55 : 1)
            .contentShape(Rectangle())
            .contextMenu {
                let isRegularMessage = message.sender != "system"
                let showsUserActions = isRegularMessage && !conversationUIModel.isSentByCurrentUser(message)
                if isRegularMessage, actionsTargetThisList {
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
                        if actionsTargetThisList {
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
                    if actionsTargetThisList {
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
                            from: blockTarget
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
        let reactionHandler: ((String) -> Void)? = actionsTargetThisList ? onReact : nil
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
                    MessageReactionChipsView(reactions: reactions, onToggleReaction: reactionHandler)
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
                    MessageReactionChipsView(reactions: reactions, onToggleReaction: reactionHandler)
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
                isHighlighted: isHighlighted,
                groupPosition: groupPosition,
                onToggleReaction: reactionHandler,
                onTapQuote: onTapQuote
            )
            .equatable()
        }
    }

    /// A failed private text message of our own can be resent through the
    /// normal send path (the context menu removes the failed original and
    /// re-submits its content).
    private func isResendableFailedMessage(_ message: BitchatMessage) -> Bool {
        guard message.isPrivate,
              conversationUIModel.isSentByCurrentUser(message),
              conversationUIModel.mediaAttachment(for: message) == nil,
              case .failed = deliveryStatus
        else { return false }
        return true
    }
}
