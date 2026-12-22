//
// RecentChatList.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

/// "Chats" section for the people sheet: direct conversations with people
/// who are not in any roster above it (offline passersby, geoDMs from a
/// channel since left). Before this section existed, those threads were
/// unreachable the moment the unread envelope cleared — still in memory,
/// no row anywhere in the UI. Renders nothing when there are none.
struct RecentChatList: View {
    @Environment(PeerListModel.self) private var peerListModel: PeerListModel?
    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette

    let chats: [RecentChatRow]
    let onTapChat: (PeerID) -> Void
    var searchQuery: String = ""

    private enum Strings {
        static let header = String(localized: "chats.section.header", defaultValue: "chats", comment: "Section header above recent direct conversations in the people sheet")
        static let unread = String(localized: "mesh_peers.state.unread", comment: "State label for a peer with unread private messages")
        static let newMessagesTooltip = String(localized: "mesh_peers.tooltip.new_messages", comment: "Tooltip for the unread messages indicator")
        static let openChatHint = String(localized: "chats.accessibility.open_hint", defaultValue: "opens this conversation", comment: "Accessibility hint on a recent chat row explaining activation opens the direct conversation")
    }

    /// Relative "5 min ago" stamps; the formatter is locale-aware.
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let filteredChats = trimmedQuery.isEmpty
            ? chats
            : chats.filter { $0.displayName.localizedCaseInsensitiveContains(trimmedQuery) }

        if !filteredChats.isEmpty {
            let lastID = filteredChats.last?.id
            let now = Date()
            VStack(alignment: .leading, spacing: 8) {
                PeopleSectionHeader(
                    icon: "bubble.left.and.bubble.right",
                    iconColor: palette.secondary,
                    title: Strings.header,
                    count: filteredChats.count
                )

                ThemedLazyCard {
                    ForEach(filteredChats) { chat in
                        let (base, suffix) = chat.displayName.splitSuffix()
                        let avatarTint = peerListModel?.colorForPeer(id: chat.peerID, isDark: colorScheme == .dark)
                            ?? palette.accent
                        let relativeTime = Self.relativeFormatter.localizedString(for: chat.lastActivity, relativeTo: now)
                        Button {
                            onTapChat(chat.peerID)
                        } label: {
                            HStack(spacing: PeopleRowMetrics.rowSpacing) {
                                PeopleRowAvatar(
                                    label: base.isEmpty ? chat.displayName : base,
                                    tint: avatarTint
                                )

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 0) {
                                        Text(base)
                                            .bitchatFont(size: 15, weight: chat.hasUnread ? .bold : .semibold)
                                            .foregroundColor(palette.primary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        if !suffix.isEmpty {
                                            Text(suffix)
                                                .bitchatFont(size: 13)
                                                .foregroundColor(palette.secondary)
                                                .lineLimit(1)
                                        }
                                    }

                                    Text(verbatim: relativeTime)
                                        .bitchatFont(size: 12)
                                        .foregroundColor(palette.secondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                if chat.hasUnread {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 8, height: 8)
                                        .help(Strings.newMessagesTooltip)
                                }

                                Image(systemName: "chevron.right")
                                    .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                                    .flipsForRightToLeftLayoutDirection(true)
                                    .foregroundColor(palette.secondary.opacity(0.6))
                            }
                            .padding(.horizontal, PeopleRowMetrics.rowHorizontalPadding)
                            .padding(.vertical, PeopleRowMetrics.rowVerticalPadding)
                            .frame(minHeight: PeopleRowMetrics.minRowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(accessibilityDescription(for: chat, relativeTime: relativeTime))
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(Strings.openChatHint)

                        if chat.id != lastID {
                            PeopleRowDivider()
                        }
                    }
                }
            }
        }
    }

    private func accessibilityDescription(for chat: RecentChatRow, relativeTime: String) -> String {
        var parts: [String] = [
            chat.displayName,
            relativeTime
        ]
        if chat.hasUnread { parts.append(Strings.unread) }
        return parts.joined(separator: ", ")
    }
}
