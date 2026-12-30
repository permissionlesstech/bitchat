//
// ChatsInboxView.swift
// bitchat
//
// Inbox-first everyday home tab: displays all private direct messages,
// mutual friends, and hybrid encrypted groups sorted by unread & recency,
// using the unified AppTopBar and ThemedCard design system.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

struct ChatsInboxView: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @Environment(\.isSplitLayout) private var isSplitLayout
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @ScaledMetric(relativeTo: .body) private var topBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette private var palette

    private var floatingTopInset: CGFloat { topBarHeight + 10 }

    let navItems: [SectionNavItem<AppRootTab>]
    let onSelectTab: (AppRootTab) -> Void
    let onOpenAddFriend: () -> Void
    let onOpenCreateGroup: () -> Void
    let onSwitchToNearby: () -> Void
    let onSwitchToPlaces: () -> Void

    @State private var debouncedSearchQuery = ""
    @State private var pendingDeleteRow: InboxChatRow?

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        let content = Group {
            if peerListModel.inboxRows.isEmpty {
                VStack(spacing: 0) {
                    banners
                    InboxNearbyBanner(
                        reachableMeshPeerCount: peerListModel.reachableMeshPeerCount,
                        onSwitchToNearby: onSwitchToNearby
                    )
                    emptyInboxState
                }
                .padding(.top, (!usesVerticalChromeRail && theme.usesGlassChrome) ? floatingTopInset : 0)
            } else {
                inboxList
            }
        }

        Group {
            if usesVerticalChromeRail {
                VStack(spacing: 0) {
                    railTitleHeader
                    content
                        .hideTopScrollEdgeEffect()
                }
            } else if theme.usesGlassChrome {
                content
                    .overlay(alignment: .top) { topBar }
            } else {
                VStack(spacing: 0) {
                    topBar
                    content
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemedRootBackground())
        .alert(
            pendingDeleteRow?.isGroup == true
                ? String(localized: "groups.leave.confirm_title", defaultValue: "Leave this group?", comment: "Confirmation dialog title before leaving a group")
                : String(localized: "content.clear.confirm_title", defaultValue: "Clear This Chat?", comment: "Confirmation dialog title before clearing chat"),
            isPresented: Binding(
                get: { pendingDeleteRow != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingDeleteRow = nil
                    }
                }
            ),
            presenting: pendingDeleteRow
        ) { row in
            Button(role: .destructive) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    peerListModel.deleteInboxChat(row)
                }
                pendingDeleteRow = nil
            } label: {
                Text(
                    row.isGroup
                        ? String(localized: "groups.action.leave", defaultValue: "Leave Group", comment: "Destructive button to leave a group")
                        : String(localized: "board.action.delete", defaultValue: "Delete", comment: "Swipe action to delete a chat")
                )
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingDeleteRow = nil
            }
        } message: { row in
            if row.isGroup {
                Text(verbatim: "Leave #\(row.displayName) and permanently erase its local chat history on this device?")
            } else {
                Text(verbatim: "Permanently delete local chat history with \(row.displayName) on this device?")
            }
        }
    }

    @ViewBuilder
    private var banners: some View {
        if appChromeModel.panicWipeBlocked {
            ConnectivityStatusBanner(issue: .panicWipeBlocked)
        }
        if let issue = ConnectivityIssue.resolve(
            bluetoothState: appChromeModel.bluetoothState,
            torBlocked: appChromeModel.torBlocked
        ) {
            ConnectivityStatusBanner(issue: issue)
        }
    }

    private var railTitleHeader: some View {
        CompactRailTitleHeader(
            title: String(localized: "tab.chats", defaultValue: "Chats", comment: "Navigation item for Chats inbox")
        )
        .stealthTripleTapPanicWipe {
            appChromeModel.requestPanicWipe()
        }
    }

    private var topBar: some View {
        AppTopBar {
            SectionNavMenu(
                currentTab: .chats,
                items: navItems,
                onSelect: onSelectTab
            )
        } trailing: {
            TopBarIconButton(
                systemImage: "person.badge.plus",
                accessibilityLabel: String(localized: "chats.accessibility.add_friend", defaultValue: "Invite or add friend", comment: "Accessibility label for add friend toolbar button"),
                action: onOpenAddFriend
            )
            .accessibilityIdentifier("bitchat.inbox.add_friend")

            TopBarIconButton(
                systemImage: "person.3.fill",
                accessibilityLabel: String(localized: "chats.accessibility.new_group", defaultValue: "New group", comment: "Accessibility label for new group toolbar button"),
                action: onOpenCreateGroup
            )
            .accessibilityIdentifier("bitchat.inbox.new_group")
        }
        .stealthTripleTapPanicWipe {
            appChromeModel.requestPanicWipe()
        }
    }

    @ViewBuilder
    private var inboxList: some View {
        let displayedRows = peerListModel.filteredInboxRows(matching: debouncedSearchQuery)
        let list = List {
            if appChromeModel.panicWipeBlocked || ConnectivityIssue.resolve(
                bluetoothState: appChromeModel.bluetoothState,
                torBlocked: appChromeModel.torBlocked
            ) != nil {
                banners
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            InboxNearbyBanner(
                reachableMeshPeerCount: peerListModel.reachableMeshPeerCount,
                onSwitchToNearby: onSwitchToNearby
            )
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            InboxSearchBar(debouncedQuery: $debouncedSearchQuery)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if displayedRows.isEmpty && !debouncedSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.bitchatSystem(size: 24))
                        .foregroundColor(palette.secondary.opacity(0.6))
                    Text(String(localized: "chats.search.no_results", defaultValue: "No matching chats", comment: "Empty state shown when inbox search finds no matches"))
                        .bitchatFont(size: 14, weight: .medium)
                        .foregroundColor(palette.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            ForEach(displayedRows) { row in
                let isSelected = isSplitLayout && privateConversationModel.selectedPeerID == row.peerID
                VStack(spacing: 0) {
                    Button {
                        privateConversationModel.openConversation(for: row.peerID)
                    } label: {
                        inboxRowView(row)
                            .background(
                                isSelected
                                    ? palette.accent.opacity(0.14)
                                    : Color.clear
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: Self.accessibilityDescription(for: row)))
                    .accessibilityHint(
                        String(
                            localized: "chats.accessibility.open_hint",
                            defaultValue: "Opens this conversation",
                            comment: "Accessibility hint on a chat row explaining activation opens the conversation"
                        )
                    )
                    .accessibilityAddTraits(isSelected ? .isSelected : [])

                    Rectangle()
                        .fill(palette.divider)
                        .frame(height: 1)
                        .padding(.leading, 72)
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            peerListModel.togglePin(for: row)
                        }
                    } label: {
                        Label(
                            row.isPinned
                                ? String(localized: "inbox.action.unpin", defaultValue: "Unpin", comment: "Swipe action to unpin a chat in the inbox")
                                : String(localized: "inbox.action.pin", defaultValue: "Pin", comment: "Swipe action to pin a chat to the top of the inbox"),
                            systemImage: row.isPinned ? "pin.slash.fill" : "pin.fill"
                        )
                    }
                    .tint(Color.orange)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            peerListModel.toggleUnread(for: row)
                        }
                    } label: {
                        Label(
                            row.hasUnread
                                ? String(localized: "inbox.action.mark_read", defaultValue: "Read", comment: "Swipe action to mark a chat as read")
                                : String(localized: "inbox.action.mark_unread", defaultValue: "Unread", comment: "Swipe action to mark a chat as unread"),
                            systemImage: row.hasUnread ? "envelope.open.fill" : "envelope.badge.fill"
                        )
                    }
                    .tint(palette.accentBlue)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button {
                        pendingDeleteRow = row
                    } label: {
                        Label(
                            row.isGroup
                                ? String(localized: "groups.action.leave", defaultValue: "Leave Group", comment: "Swipe action to leave a group")
                                : String(localized: "board.action.delete", defaultValue: "Delete", comment: "Swipe action to delete a chat"),
                            systemImage: "trash.fill"
                        )
                    }
                    .tint(.red)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            peerListModel.toggleMute(for: row)
                        }
                    } label: {
                        Label(
                            row.isMuted
                                ? String(localized: "inbox.action.unmute", defaultValue: "Unmute", comment: "Swipe action to unmute a chat")
                                : String(localized: "inbox.action.mute", defaultValue: "Mute", comment: "Swipe action to mute notifications for a chat"),
                            systemImage: row.isMuted ? "bell.fill" : "bell.slash.fill"
                        )
                    }
                    .tint(Color.indigo)
                }
                .contextMenu {
                    Button {
                        peerListModel.togglePin(for: row)
                    } label: {
                        Label(
                            row.isPinned
                                ? String(localized: "inbox.action.unpin", defaultValue: "Unpin", comment: "Context menu action to unpin a chat")
                                : String(localized: "inbox.action.pin", defaultValue: "Pin", comment: "Context menu action to pin a chat"),
                            systemImage: row.isPinned ? "pin.slash" : "pin"
                        )
                    }

                    Button {
                        peerListModel.toggleUnread(for: row)
                    } label: {
                        Label(
                            row.hasUnread
                                ? String(localized: "inbox.action.mark_read", defaultValue: "Mark as Read", comment: "Context menu action to mark a chat as read")
                                : String(localized: "inbox.action.mark_unread", defaultValue: "Mark as Unread", comment: "Context menu action to mark a chat as unread"),
                            systemImage: row.hasUnread ? "envelope.open" : "envelope.badge"
                        )
                    }

                    Button {
                        peerListModel.toggleMute(for: row)
                    } label: {
                        Label(
                            row.isMuted
                                ? String(localized: "inbox.action.unmute", defaultValue: "Unmute", comment: "Context menu action to unmute a chat")
                                : String(localized: "inbox.action.mute", defaultValue: "Mute", comment: "Context menu action to mute notifications for a chat"),
                            systemImage: row.isMuted ? "bell" : "bell.slash"
                        )
                    }

                    Divider()

                    Button(role: .destructive) {
                        pendingDeleteRow = row
                    } label: {
                        Label(
                            row.isGroup
                                ? String(localized: "groups.action.leave", defaultValue: "Leave Group", comment: "Context menu action to leave a group")
                                : String(localized: "board.action.delete", defaultValue: "Delete", comment: "Context menu action to delete a chat"),
                            systemImage: "trash"
                        )
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif

        if !usesVerticalChromeRail && theme.usesGlassChrome {
            list
                .contentMargins(.top, floatingTopInset, for: .scrollContent)
                .contentMargins(.top, floatingTopInset, for: .scrollIndicators)
        } else {
            list
        }
    }

    static func accessibilityDescription(for row: InboxChatRow, relativeTo now: Date = Date()) -> String {
        var parts: [String] = [row.displayName]

        if row.isGroup {
            parts.append(
                String(
                    format: String(localized: "groups.member_count %@", comment: "Member count shown next to a group name; placeholder is the count"),
                    locale: .current,
                    "\(row.memberCount)"
                )
            )
        }

        if !row.subtitle.isEmpty {
            parts.append(row.subtitle)
        }

        switch row.reachability {
        case .meshConnected:
            parts.append(String(localized: "content.accessibility.connected_mesh", comment: "Accessibility label for mesh-connected peer indicator"))
        case .meshReachable:
            parts.append(String(localized: "content.accessibility.reachable_mesh", comment: "Accessibility label for mesh-reachable peer indicator"))
        case .nostr:
            parts.append(String(localized: "content.accessibility.available_nostr", comment: "Accessibility label for Nostr-available peer indicator"))
        case .group:
            parts.append(String(localized: "encryption.status.secured", comment: "Short encryption label for an encrypted group"))
        case .offline:
            parts.append(String(localized: "mesh_peers.state.offline", comment: "State label for a peer that is not currently reachable"))
        }

        if row.hasUnread {
            parts.append(String(localized: "mesh_peers.state.unread", comment: "State label for a peer with unread private messages"))
        }
        if row.isPinned {
            parts.append("Pinned")
        }
        if row.isMuted {
            parts.append(String(localized: "walkie.action.muted", defaultValue: "Muted", comment: "State label for a muted conversation"))
        }
        if row.disappearingTimer != .off {
            parts.append(row.disappearingTimer.displayName)
        }
        if let lastActivity = row.lastActivity {
            parts.append(Self.relativeFormatter.localizedString(for: lastActivity, relativeTo: now))
        }

        return parts.joined(separator: ", ")
    }

    private func inboxRowView(_ row: InboxChatRow) -> some View {
        HStack(spacing: 12) {
            avatarView(for: row)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.displayName)
                        .bitchatFont(size: 15, weight: row.hasUnread ? .bold : .semibold)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)

                    if row.isGroup {
                        Text(verbatim: "\(row.memberCount)")
                            .bitchatFont(size: 11, weight: .medium)
                            .foregroundColor(palette.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(palette.cardBackground)
                            .clipShape(Capsule())
                    }

                    if row.disappearingTimer != .off {
                        Image(systemName: row.disappearingTimer.iconName)
                            .font(.bitchatSystem(size: 11))
                            .foregroundColor(palette.secondary)
                    }

                    Spacer(minLength: 4)

                    if let lastActivity = row.lastActivity {
                        Text(Self.relativeFormatter.localizedString(for: lastActivity, relativeTo: Date()))
                            .bitchatFont(size: 12)
                            .foregroundColor(row.hasUnread ? palette.accent : palette.secondary)
                    }
                }

                HStack(spacing: 6) {
                    reachabilityGlyph(for: row.reachability)
                    Text(row.subtitle)
                        .bitchatFont(size: 13)
                        .foregroundColor(row.hasUnread ? palette.primary : palette.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if row.isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.bitchatSystem(size: 11, weight: .medium))
                            .foregroundColor(palette.secondary)
                    }
                    if row.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.bitchatSystem(size: 11, weight: .medium))
                            .foregroundColor(Color.orange)
                    }
                    if row.hasUnread {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func avatarView(for row: InboxChatRow) -> some View {
        let tint: Color = row.isGroup
            ? palette.accent
            : peerListModel.colorForPeer(id: row.peerID, isDark: colorScheme == .dark)
        return ZStack {
            Circle()
                .fill(tint.opacity(0.18))
                .frame(width: 44, height: 44)
            if row.isGroup {
                Image(systemName: "person.3.fill")
                    .font(.bitchatSystem(size: 16, weight: .semibold))
                    .foregroundColor(tint)
            } else {
                Text(String(row.displayName.prefix(1)).uppercased())
                    .bitchatFont(size: 17, weight: .bold)
                    .foregroundColor(tint)
            }
        }
    }

    @ViewBuilder
    private func reachabilityGlyph(for reachability: InboxChatRow.Reachability) -> some View {
        switch reachability {
        case .meshConnected:
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.bitchatSystem(size: 11))
                .foregroundColor(palette.accentBlue)
        case .meshReachable:
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.bitchatSystem(size: 11))
                .foregroundColor(palette.accentBlue)
        case .nostr:
            Image(systemName: "globe")
                .font(.bitchatSystem(size: 11))
                .foregroundColor(.purple)
        case .group:
            Image(systemName: "lock.fill")
                .font(.bitchatSystem(size: 10))
                .foregroundColor(palette.secondary)
        case .offline:
            EmptyView()
        }
    }

    private var emptyInboxState: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 36)

                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.bitchatSystem(size: 42))
                    .foregroundColor(palette.accent)
                    .padding(18)
                    .background(palette.accent.opacity(0.14))
                    .clipShape(Circle())

                VStack(spacing: 8) {
                    Text(String(localized: "chats.empty.title", defaultValue: "Private chats that work anywhere", comment: "Empty inbox headline"))
                        .bitchatFont(size: 20, weight: .bold)
                        .foregroundColor(palette.primary)
                        .multilineTextAlignment(.center)

                    Text(String(localized: "chats.empty.subtitle", defaultValue: "End-to-end encrypted over the internet and automatically offline over Bluetooth mesh when signal drops.", comment: "Empty inbox description"))
                        .bitchatFont(size: 14)
                        .foregroundColor(palette.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 24)

                VStack(spacing: 10) {
                    Button(action: onOpenAddFriend) {
                        Label(
                            String(localized: "chats.empty.invite_cta", defaultValue: "Invite a Friend", comment: "Primary CTA in empty Chats tab"),
                            systemImage: "person.badge.plus"
                        )
                        .bitchatFont(size: 15, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(palette.accent)
                        .foregroundColor(palette.accentForeground)
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button(action: onOpenCreateGroup) {
                        Label(
                            String(localized: "chats.empty.group_cta", defaultValue: "Create a Group", comment: "Secondary CTA in empty Chats tab"),
                            systemImage: "person.3.fill"
                        )
                        .bitchatFont(size: 15, weight: .medium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(palette.cardBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(palette.cardBorder, lineWidth: 1)
                        )
                        .foregroundColor(palette.primary)
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 28)

                HStack(spacing: 10) {
                    Button(action: onSwitchToNearby) {
                        Label(
                            String(localized: "chats.empty.nearby_shortcut", defaultValue: "Nearby Mesh", comment: "Shortcut pill to Nearby tab"),
                            systemImage: "antenna.radiowaves.left.and.right"
                        )
                        .bitchatFont(size: 13, weight: .medium)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(palette.cardBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(palette.cardBorder, lineWidth: 1)
                        )
                        .foregroundColor(palette.primary)
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button(action: onSwitchToPlaces) {
                        Label(
                            String(localized: "chats.empty.places_shortcut", defaultValue: "Explore Places", comment: "Shortcut pill to Places tab"),
                            systemImage: "globe.americas.fill"
                        )
                        .bitchatFont(size: 13, weight: .medium)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(palette.cardBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                                .stroke(palette.cardBorder, lineWidth: 1)
                        )
                        .foregroundColor(palette.primary)
                        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)

                Spacer(minLength: 24)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// Isolated nearby-mesh banner observing `PublicChatModel` locally so BLE mesh
/// chatter never invalidates `ChatsInboxView.body` or re-diffs the inbox list.
private struct InboxNearbyBanner: View {
    @Environment(PublicChatModel.self) private var publicChatModel
    @ThemedPalette private var palette

    let reachableMeshPeerCount: Int
    let onSwitchToNearby: () -> Void

    var body: some View {
        let unreadCount = publicChatModel.unreadMeshMessageCount
        let hasUnread = unreadCount > 0
        if reachableMeshPeerCount > 0 || hasUnread {
            Button(action: onSwitchToNearby) {
                HStack(spacing: 10) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.bitchatSystem(size: 14, weight: .semibold))
                            .foregroundColor(palette.accentBlue)
                        if hasUnread {
                            Circle()
                                .fill(palette.alertRed)
                                .frame(width: 7, height: 7)
                                .offset(x: 3, y: -2)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            hasUnread
                                ? (unreadCount == 1
                                    ? String(localized: "chats.nearby_banner.unread_one", defaultValue: "New message in Nearby", comment: "Banner headline in Chats tab when 1 unread message arrived in Nearby mesh")
                                    : String(
                                        format: String(localized: "chats.nearby_banner.unread_many", defaultValue: "%lld new messages in Nearby", comment: "Banner headline in Chats tab when multiple unread messages arrived in Nearby mesh"),
                                        locale: .current,
                                        unreadCount
                                    ))
                                : (reachableMeshPeerCount == 1
                                    ? String(localized: "chats.nearby_banner.one", defaultValue: "1 person nearby on Bluetooth mesh", comment: "Banner in Chats tab when 1 BLE peer is reachable")
                                    : String(
                                        format: String(localized: "chats.nearby_banner.many", defaultValue: "%lld people nearby on Bluetooth mesh", comment: "Banner in Chats tab when multiple BLE peers are reachable"),
                                        locale: .current,
                                        reachableMeshPeerCount
                                    ))
                        )
                        .bitchatFont(size: 13, weight: hasUnread ? .semibold : .medium)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)

                        if let preview = publicChatModel.latestUnreadMeshPreview, hasUnread {
                            Text(verbatim: "@\(preview.sender): \(preview.text)")
                                .bitchatFont(size: 12)
                                .foregroundColor(palette.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 4)

                    if hasUnread {
                        Text(verbatim: "\(unreadCount)")
                            .bitchatFont(size: 11, weight: .bold)
                            .foregroundColor(palette.accentForeground)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(palette.accentBlue)
                            .clipShape(Capsule())
                    }

                    Image(systemName: "chevron.right")
                        .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                        .flipsForRightToLeftLayoutDirection(true)
                        .foregroundColor(palette.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(palette.accentBlue.opacity(hasUnread ? 0.16 : 0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                        .stroke(palette.accentBlue.opacity(hasUnread ? 0.35 : 0.22), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 4)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Isolated search bar owning draft text and debounce state so per-keystroke
/// updates do not re-evaluate `ChatsInboxView.body` or re-diff the inbox list.
private struct InboxSearchBar: View {
    @ThemedPalette private var palette
    @Binding var debouncedQuery: String

    @State private var draftQuery: String
    @State private var debounceTask: Task<Void, Never>?

    /// The parent keeps the applied query while this bar is removed (the inbox
    /// emptied) and still filters by it when the bar comes back. Start the
    /// field from that query so the text and the clear button match the filter.
    init(debouncedQuery: Binding<String>) {
        _debouncedQuery = debouncedQuery
        _draftQuery = State(initialValue: debouncedQuery.wrappedValue)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.bitchatSystem(size: 13, weight: .medium))
                .foregroundColor(palette.secondary)

            TextField(
                String(localized: "chats.search.placeholder", defaultValue: "Search chats and messages", comment: "Search bar placeholder in Chats inbox"),
                text: $draftQuery
            )
            .textFieldStyle(.plain)
            .bitchatFont(size: 14)
            .foregroundColor(palette.primary)
            .autocorrectionDisabled(true)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .submitLabel(.search)
            #endif

            if !draftQuery.isEmpty {
                Button {
                    debounceTask?.cancel()
                    draftQuery = ""
                    debouncedQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.bitchatSystem(size: 14))
                        .foregroundColor(palette.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "common.clear", defaultValue: "Clear", comment: "Clear search query button"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                .stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .onChange(of: draftQuery) { _, newValue in
            debounceTask?.cancel()
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                debouncedQuery = ""
                return
            }
            debounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard !Task.isCancelled else { return }
                debouncedQuery = newValue
            }
        }
        .onDisappear {
            debounceTask?.cancel()
        }
    }
}
