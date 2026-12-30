//
// TextMessageView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
import BitFoundation

struct TextMessageView: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme: ColorScheme
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette
    @Environment(ConversationUIModel.self) private var conversationUIModel

    let message: BitchatMessage
    private let privatePeer: PeerID?
    private let reactions: [AggregatedReaction]
    private let isQuoteVerified: Bool
    private let isHighlighted: Bool
    private let groupPosition: MessageGroupPosition
    private let onToggleReaction: ((String) -> Void)?
    private let onTapQuote: ((String, String) -> Void)?
    @State private var isExpanded = false
    @State private var showDeliveryDetail = false

    private var deliveryStatus: DeliveryStatus { message.deliveryStatus }

    init(
        message: BitchatMessage,
        privatePeer: PeerID? = nil,
        reactions: [AggregatedReaction] = [],
        isQuoteVerified: Bool = false,
        isHighlighted: Bool = false,
        groupPosition: MessageGroupPosition = .standalone,
        onToggleReaction: ((String) -> Void)? = nil,
        onTapQuote: ((String, String) -> Void)? = nil
    ) {
        self.message = message
        self.privatePeer = privatePeer
        self.reactions = reactions
        self.isQuoteVerified = isQuoteVerified
        self.isHighlighted = isHighlighted
        self.groupPosition = groupPosition
        self.onToggleReaction = onToggleReaction
        self.onTapQuote = onTapQuote
    }

    nonisolated static func == (lhs: TextMessageView, rhs: TextMessageView) -> Bool {
        lhs.message == rhs.message
            && lhs.privatePeer == rhs.privatePeer
            && lhs.reactions == rhs.reactions
            && lhs.isQuoteVerified == rhs.isQuoteVerified
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.groupPosition == rhs.groupPosition
    }

    var body: some View {
        Group {
            if theme.usesGlassChrome {
                modernGlassBody
            } else {
                matrixBody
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
        // Collapse the revealed caption when the status advances (e.g.
        // sending → sent → delivered) so a detail opened for one state
        // doesn't linger and silently morph into another. Guarded write:
        // under a message storm many rows change status within one frame,
        // and an unconditional state write per change trips SwiftUI's
        // "tried to update multiple times per frame" re-entrancy warning.
        .onChange(of: deliveryStatus) {
            if showDeliveryDetail {
                showDeliveryDetail = false
            }
        }
        .onChange(of: message.id) {
            if isExpanded {
                isExpanded = false
            }
        }
    }

    /// Modern Liquid Glass chat bubble layout (no IRC `<@name>` brackets).
    /// Own messages sit right-aligned in accent bubbles; incoming messages sit
    /// left-aligned in crisp card bubbles with a clean sender label above in
    /// group and public rooms (omitted in 1:1 DMs where the header names them).
    private var modernGlassBody: some View {
        let scan = message.contentScan
        let parsedReply = MessageInteractionCodec.parseReply(from: message.content)
        let showsDeliveryStatus = conversationUIModel.showsDeliveryStatus(for: message, status: deliveryStatus)
        let isSelf = conversationUIModel.isSentByCurrentUser(message)
        let isOneToOneDM = (privatePeer != nil) && (privatePeer?.isGroup == false)
        let metadataVisibility = MessageGroupingPolicy.metadataVisibility(
            isSelf: isSelf,
            isOneToOneDM: isOneToOneDM,
            isBridged: message.isBridged,
            groupPosition: groupPosition,
            deliveryStatus: deliveryStatus,
            showsDeliveryStatus: showsDeliveryStatus
        )
        let bubbleShape = UnevenRoundedRectangle(
            cornerRadii: groupPosition.bubbleCornerRadii(isSelf: isSelf),
            style: .continuous
        )

        return HStack(alignment: .bottom, spacing: 0) {
            if isSelf {
                Spacer(minLength: 44)
            }

            VStack(alignment: isSelf ? .trailing : .leading, spacing: 3) {
                if metadataVisibility.showsHeader {
                    MessageSenderHeaderView(message: message, privatePeer: privatePeer)
                }

                VStack(alignment: .leading, spacing: 6) {
                    if let parsedReply, !isQuoteVerified {
                        unverifiedQuoteText(
                            parsedReply,
                            color: isSelf ? palette.accentForeground.opacity(0.8) : palette.secondary
                        )
                    } else if let parsedReply {
                        let quoteTint = isSelf
                            ? palette.accentForeground
                            : conversationUIModel.colorForSenderName(
                                parsedReply.quotedSender,
                                isDark: colorScheme == .dark
                            )
                        Button {
                            onTapQuote?(parsedReply.quotedSender, parsedReply.quotedSnippet)
                        } label: {
                            HStack(spacing: 6) {
                                Capsule()
                                    .fill(quoteTint.opacity(isSelf ? 0.8 : 0.85))
                                    .frame(width: 2.5)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: parsedReply.quotedSender)
                                        .bitchatFont(size: 11, weight: .semibold)
                                        .foregroundColor(isSelf ? palette.accentForeground.opacity(0.95) : quoteTint)
                                        .lineLimit(1)
                                    Text(verbatim: parsedReply.quotedSnippet)
                                        .bitchatFont(size: 11)
                                        .foregroundColor(isSelf ? palette.accentForeground.opacity(0.8) : palette.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                isSelf
                                    ? Color.white.opacity(0.16)
                                    : quoteTint.opacity(0.09)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Text(conversationUIModel.formatMessageBody(message, colorScheme: colorScheme, theme: theme))
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(scan.isLongForDisplay && !isExpanded ? TransportConfig.uiLongMessageLineLimit : nil)

                    if scan.isLongForDisplay {
                        let labelKey = isExpanded
                            ? String(localized: "content.message.show_less")
                            : String(localized: "content.message.show_more")
                        Button(labelKey) {
                            isExpanded.toggle()
                        }
                        .bitchatFont(size: 12, weight: .semibold)
                        .foregroundColor(isSelf ? palette.accentForeground.opacity(0.9) : palette.accentBlue)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    bubbleShape
                        .fill(isSelf ? palette.accent : palette.cardBackground)
                )
                .overlay(
                    bubbleShape
                        .stroke(isSelf ? Color.clear : palette.cardBorder, lineWidth: 1)
                )

                // Payment chips (Lightning / Cashu)
                if !scan.lightningLinks.isEmpty || !scan.cashuLinks.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(scan.lightningLinks, id: \.self) { link in
                            PaymentChipView(paymentType: .lightning(link))
                        }
                        ForEach(scan.cashuLinks, id: \.self) { link in
                            PaymentChipView(paymentType: .cashu(link), isOwnMessage: isSelf)
                        }
                    }
                    .padding(.top, 2)
                }

                if metadataVisibility.showsFooterRow {
                    MessageMetadataFooterView(
                        message: message,
                        visibility: metadataVisibility,
                        deliveryStatus: deliveryStatus,
                        showDeliveryDetail: $showDeliveryDetail
                    )
                }

                if !reactions.isEmpty {
                    MessageReactionChipsView(
                        reactions: reactions,
                        onToggleReaction: onToggleReaction
                    )
                    .padding(.top, 1)
                }
            }

            if !isSelf {
                Spacer(minLength: 44)
            }
        }
    }

    /// A quote without its source in the timeline, as the plain text its sender
    /// typed: no author color, no quote block and nothing to tap, so it does not
    /// look like something the named person said.
    private func unverifiedQuoteText(_ reply: ParsedReplyContent, color: Color) -> some View {
        Text(verbatim: "> @\(reply.quotedSender): \(reply.quotedSnippet)")
            .bitchatFont(size: 13)
            .foregroundColor(color)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
    }

    /// Classic Matrix terminal layout preserving inline `<@name> message [HH:mm]`.
    private var matrixBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Heavy token scans run once per message, not once per render
            let scan = message.contentScan
            let parsedReply = MessageInteractionCodec.parseReply(from: message.content)
            let showsDeliveryStatus = conversationUIModel.showsDeliveryStatus(for: message, status: deliveryStatus)

            if let parsedReply, !isQuoteVerified {
                unverifiedQuoteText(parsedReply, color: palette.secondary)
                    .padding(.bottom, 4)
            } else if let parsedReply {
                let quoteTint = conversationUIModel.colorForSenderName(
                    parsedReply.quotedSender,
                    isDark: colorScheme == .dark
                )
                Button {
                    onTapQuote?(parsedReply.quotedSender, parsedReply.quotedSnippet)
                } label: {
                    HStack(spacing: 6) {
                        Capsule()
                            .fill(quoteTint.opacity(0.85))
                            .frame(width: 2.5)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: "@\(parsedReply.quotedSender)")
                                .bitchatFont(size: 11, weight: .semibold)
                                .foregroundColor(quoteTint)
                                .lineLimit(1)
                            Text(verbatim: parsedReply.quotedSnippet)
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(quoteTint.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
            }
            // Baseline alignment keeps leading badges and delivery glyphs on
            // the first text line rather than hanging below its visual center.
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                MessageLeadingBadges(
                    isBridged: message.isBridged,
                    showsVerifiedSeal: conversationUIModel.showsVerifiedSeal(for: message, in: privatePeer)
                )
                Text(conversationUIModel.formatMessage(message, colorScheme: colorScheme, theme: theme))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(scan.isLongForDisplay && !isExpanded ? TransportConfig.uiLongMessageLineLimit : nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                if showsDeliveryStatus {
                    MessageDeliveryStatusButton(status: deliveryStatus, showDetail: $showDeliveryDetail)
                }
            }

            if showsDeliveryStatus {
                MessageDeliveryDetailCaption(status: deliveryStatus, showDetail: showDeliveryDetail)
                    .padding(.top, 2)
            }
            
            // Expand/Collapse for very long messages
            if scan.isLongForDisplay {
                let labelKey = isExpanded ? String(localized: "content.message.show_less") : String(localized: "content.message.show_more")
                Button(labelKey) {
                    isExpanded.toggle()
                }
                .bitchatFont(size: 11, weight: .medium)
                .foregroundColor(palette.accentBlue)
                .padding(.top, 4)
            }

            // Render payment chips (Lightning / Cashu) with rounded background
            if !scan.lightningLinks.isEmpty || !scan.cashuLinks.isEmpty {
                HStack(spacing: 8) {
                    ForEach(scan.lightningLinks, id: \.self) { link in
                        PaymentChipView(paymentType: .lightning(link))
                    }
                    ForEach(scan.cashuLinks, id: \.self) { link in
                        PaymentChipView(
                            paymentType: .cashu(link),
                            isOwnMessage: conversationUIModel.isSentByCurrentUser(message)
                        )
                    }
                }
                .padding(.top, 6)
                .padding(.leading, 2)
            }

            if !reactions.isEmpty {
                MessageReactionChipsView(
                    reactions: reactions,
                    onToggleReaction: onToggleReaction
                )
                .padding(.top, 4)
            }
        }
    }
}

struct MessageReactionChipsView: View {
    @ThemedPalette private var palette
    let reactions: [AggregatedReaction]
    let onToggleReaction: ((String) -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(reactions) { reaction in
                Button {
                    onToggleReaction?(reaction.emoji)
                } label: {
                    HStack(spacing: 3) {
                        Text(verbatim: reaction.emoji)
                            .font(.bitchatSystem(size: 12))
                        if reaction.count > 1 {
                            Text(verbatim: "\(reaction.count)")
                                .bitchatFont(size: 11, weight: .semibold)
                                .foregroundColor(reaction.includesCurrentUser ? palette.accent : palette.secondary)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        reaction.includesCurrentUser
                            ? palette.accent.opacity(0.16)
                            : palette.secondary.opacity(0.10)
                    )
                    .overlay(
                        Capsule()
                            .stroke(
                                reaction.includesCurrentUser
                                    ? palette.accent.opacity(0.45)
                                    : palette.cardBorder,
                                lineWidth: 1
                            )
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// Wrapped in #if DEBUG because the preview depends on _PreviewHelpers
// (PreviewKeychainManager, BitchatMessage.preview), a development asset
// excluded from archive builds.
#if DEBUG
#Preview {
    let keychain = PreviewKeychainManager()
    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: NostrIdentityBridge(),
        identityManager: SecureIdentityStateManager(keychain)
    )
    let privateConversationModel = PrivateConversationModel(
        chatViewModel: viewModel,
        conversations: viewModel.conversations
    )
    let conversationUIModel = ConversationUIModel(
        chatViewModel: viewModel,
        privateConversationModel: privateConversationModel,
        conversations: viewModel.conversations
    )
    
    Group {
        List {
            TextMessageView(message: .preview)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets())
                .listRowBackground(EmptyView())
        }
        .environment(\.colorScheme, .light)
        
        List {
            TextMessageView(message: .preview)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets())
                .listRowBackground(EmptyView())
        }
        .environment(\.colorScheme, .dark)
    }
    .environment(conversationUIModel)
}
#endif
