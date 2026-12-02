import BitFoundation
import SwiftUI

/// "Groups" section for the people sheet: one card row per private group
/// this device belongs to, tappable to open the group chat window.
struct GroupChatList: View {
    @ThemedPalette private var palette

    let groups: [GroupChatRow]
    let onTapGroup: (PeerID) -> Void
    var searchQuery: String = ""

    private enum Strings {
        static let header = String(localized: "groups.section.header", comment: "Section header above the private groups list")
        static let creator = String(localized: "groups.state.creator", comment: "State label for a group the user created")
        static let unread = String(localized: "mesh_peers.state.unread", comment: "State label for a peer with unread private messages")
        static let newMessagesTooltip = String(localized: "mesh_peers.tooltip.new_messages", comment: "Tooltip for the unread messages indicator")
        static let openGroupHint = String(localized: "groups.accessibility.open_group_hint", comment: "Accessibility hint on a group row explaining activation opens the group chat")
        static let memberCountFormat = String(localized: "groups.member_count %@", comment: "Member count shown next to a group name; placeholder is the count")
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let filteredGroups = trimmedQuery.isEmpty
            ? groups
            : groups.filter { $0.name.localizedCaseInsensitiveContains(trimmedQuery) }

        if !filteredGroups.isEmpty {
            let lastID = filteredGroups.last?.id
            VStack(alignment: .leading, spacing: 8) {
                PeopleSectionHeader(
                    icon: "person.3.fill",
                    iconColor: palette.accent,
                    title: Strings.header,
                    count: filteredGroups.count
                )

                ThemedCard(padding: 0, spacing: 0) {
                    ForEach(filteredGroups) { group in
                        Button {
                            onTapGroup(group.peerID)
                        } label: {
                            HStack(spacing: PeopleRowMetrics.rowSpacing) {
                                PeopleRowAvatar(
                                    label: group.name,
                                    systemImage: "person.3.fill",
                                    tint: palette.accent
                                )

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        hashtagText(for: group)
                                            .bitchatFont(size: 15, weight: group.hasUnread ? .bold : .semibold)
                                            .foregroundColor(palette.primary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        if group.isCreator {
                                            Image(systemName: "crown.fill")
                                                .font(.system(size: 11))
                                                .foregroundColor(.yellow)
                                                .help(Strings.creator)
                                        }
                                    }

                                    Text(String(format: Strings.memberCountFormat, locale: .current, "\(group.memberCount)"))
                                        .bitchatFont(size: 12)
                                        .foregroundColor(palette.secondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                if group.hasUnread {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 8, height: 8)
                                        .help(Strings.newMessagesTooltip)
                                }

                                Image(systemName: "chevron.right")
                                    .font(.system(size: ChromeMetrics.rowChevronSize, weight: .semibold))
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
                        .accessibilityLabel(accessibilityDescription(for: group))
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(Strings.openGroupHint)

                        if group.id != lastID {
                            PeopleRowDivider()
                        }
                    }
                }
            }
        }
    }

    /// "#name", not localized: there is nothing to translate, and a
    /// letterless "#%@" catalog key breaks string catalog symbol generation
    /// (SwiftPM's default build system). It renders as the localized lookup
    /// did: the name is isolated (the lookup isolates names containing
    /// right-to-left text; isolating every name renders the same), so the
    /// "#" stays on the same side of RTL names, and the text is tagged with
    /// the app language, as text from a localization table is.
    private func hashtagText(for group: GroupChatRow) -> Text {
        var hashtag = AttributedString("#\u{2068}\(group.name)\u{2069}")
        hashtag[AttributeScopes.FoundationAttributes.LanguageIdentifierAttribute.self] = Bundle.main.preferredLocalizations.first ?? "en"
        return Text(hashtag)
    }

    private func accessibilityDescription(for group: GroupChatRow) -> String {
        var parts: [String] = [
            group.name,
            String(format: Strings.memberCountFormat, locale: .current, "\(group.memberCount)")
        ]
        if group.isCreator { parts.append(Strings.creator) }
        if group.hasUnread { parts.append(Strings.unread) }
        return parts.joined(separator: ", ")
    }
}
