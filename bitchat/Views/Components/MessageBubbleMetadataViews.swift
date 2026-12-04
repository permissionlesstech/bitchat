//
// MessageBubbleMetadataViews.swift
// bitchat
//
// Shared Liquid Glass sender header (username + inline timestamp), grouped
// footer metadata (timestamp + delivery status), and grouped bubble corner
// radii used across text and media message rows.
//

import BitFoundation
import SwiftUI

/// Sender header shown above the first bubble of an incoming burst in public
/// and group rooms, placing the timestamp inline with the sender name to avoid
/// a separate footer line.
struct MessageSenderHeaderView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette
    @Environment(ConversationUIModel.self) private var conversationUIModel

    let message: BitchatMessage
    let privatePeer: PeerID?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            MessageLeadingBadges(
                isBridged: message.isBridged,
                showsVerifiedSeal: conversationUIModel.showsVerifiedSeal(for: message, in: privatePeer)
            )
            Text(conversationUIModel.formatModernSenderName(message, colorScheme: colorScheme, theme: theme))
                .lineLimit(1)
            Text(verbatim: message.formattedTimestamp)
                .bitchatFont(size: 10)
                .foregroundColor(palette.secondary.opacity(0.75))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 6)
        }
        .padding(.leading, 4)
    }
}

/// Compact metadata footer below a Liquid Glass message bubble.
///
/// Incoming messages in public/group chats already display their bridged badge
/// and timestamp on `MessageSenderHeaderView`, so they omit this row entirely.
/// Self messages and 1:1 DM incoming messages show the timestamp on the final
/// message of a grouped burst, while actionable delivery states (sending,
/// partial, carried, failed) always surface on their own row.
struct MessageMetadataFooterView: View {
    @ThemedPalette private var palette

    let message: BitchatMessage
    let visibility: MessageMetadataVisibility
    let deliveryStatus: DeliveryStatus
    @Binding var showDeliveryDetail: Bool

    var body: some View {
        HStack(spacing: 4) {
            if visibility.showsFooterBridgedBadge {
                MessageLeadingBadges(isBridged: true)
            }
            if visibility.showsFooterTimestamp {
                Text(verbatim: message.formattedTimestamp)
                    .bitchatFont(size: 10)
                    .foregroundColor(palette.secondary.opacity(0.75))
            }
            if visibility.showsFooterDeliveryStatus {
                MessageDeliveryStatusButton(status: deliveryStatus, showDetail: $showDeliveryDetail)
            }
        }
        .padding(.horizontal, 4)

        if visibility.showsFooterDeliveryStatus {
            MessageDeliveryDetailCaption(status: deliveryStatus, showDetail: showDeliveryDetail)
        }
    }
}

extension MessageGroupPosition {
    /// Liquid Glass text bubble corner radii: outer corners stay full (`18pt`),
    /// while touching corners on the sender's side tighten (`6pt`) between
    /// grouped consecutive bubbles.
    func bubbleCornerRadii(isSelf: Bool) -> RectangleCornerRadii {
        let full: CGFloat = 18
        let grouped: CGFloat = 6
        if isSelf {
            return RectangleCornerRadii(
                topLeading: full,
                bottomLeading: full,
                bottomTrailing: isLastInGroup ? full : grouped,
                topTrailing: isFirstInGroup ? full : grouped
            )
        } else {
            return RectangleCornerRadii(
                topLeading: isFirstInGroup ? full : grouped,
                bottomLeading: isLastInGroup ? full : grouped,
                bottomTrailing: full,
                topTrailing: full
            )
        }
    }
}
