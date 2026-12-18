//
// ContentNavigationRail.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)
import BitFoundation
import SwiftUI

/// The vertical rail owns its live status subscriptions only while it is
/// visible. Room actions are shared with the horizontal header.
@MainActor
struct ContentNavigationRail: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(BoardAlertsModel.self) private var boardAlertsModel
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @ObservedObject private var bridgeService = BridgeService.shared
    private let pttPreferences = PTTPreferences.shared
    private let profileStore = NostrProfileStore.shared
    @ThemedPalette private var palette
    @State private var railBoardPosts: [BoardPostPacket] = []
    @AppStorage(AppInfoView.selectedPaneStorageKey) private var appInfoSelectedPane: AppInfoView.Pane = .info

    let layout: DuoVerticalRailLayout
    let selectedTab: AppRootTab
    let navItems: [SectionNavItem<AppRootTab>]
    let isSplitLayout: Bool
    let isPrivateChatOpen: Bool
    let nearbyCockpitMode: NearbyCockpitMode
    let activePlaceChannel: GeohashChannel?
    let activePlaceMode: PlaceRoomMode
    @Binding var placesTabMode: PlacesTabMode
    @Binding var placeShareRequestToken: Int
    @Binding var sheets: ContentSheetState
    let search: PublicChatSearch
    let onSelectTab: (AppRootTab) -> Void
    let onOpenPeople: () -> Void
    let onOpenWalkieTalkie: () -> Void
    let onToggleSearch: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if layout.edge == .trailing {
                Spacer(minLength: 0)
            }
            DuoVerticalRail(
                layout: layout,
                currentTab: selectedTab,
                navItems: navItems,
                actions: actions,
                onSelectTab: onSelectTab,
                onTripleTapPanic: { appChromeModel.requestPanicWipe() }
            )
            if layout.edge == .leading {
                Spacer(minLength: 0)
            }
        }
        .ignoresSafeArea(.container, edges: layout.ignoredSafeAreaEdges)
        .onReceive(BoardStore.shared.$postsSnapshot) { posts in
            railBoardPosts = posts
        }
    }

    private var actions: [DuoRailActionItem] {
        switch selectedTab {
        case .chats:
            return chatActions
        case .nearby:
            return nearbyActions
        case .places:
            if let activePlaceChannel {
                return placeActions(for: activePlaceChannel)
            }
            return directoryActions
        case .settings:
            return settingsActions
        }
    }

    private var chatActions: [DuoRailActionItem] {
        return [
            DuoRailActionItem(
                id: "chats.addFriend",
                systemImage: "person.badge.plus",
                accessibilityLabel: String(localized: "chats.accessibility.add_friend", defaultValue: "Invite or add friend", comment: "Accessibility label for add friend toolbar button"),
                action: { sheets.showAddFriend = true }
            ),
            DuoRailActionItem(
                id: "chats.newGroup",
                systemImage: "person.3.fill",
                accessibilityLabel: String(localized: "chats.accessibility.new_group", defaultValue: "New group", comment: "Accessibility label for new group toolbar button"),
                action: { sheets.showCreateGroup = true }
            )
        ]
    }

    private var railMeshHasNotices: Bool {
        let nowMs = UInt64(max(0, Date().timeIntervalSince1970) * 1000)
        return railBoardPosts.contains { $0.geohash.isEmpty && $0.expiresAt > nowMs }
    }

    private var nearbyActions: [DuoRailActionItem] {
        let someoneSpeaking = conversationUIModel.activeLiveVoiceTalker != nil
        let unseenNotices = boardAlertsModel.unseenCount(forGeohash: "")
        let hasNotices = railMeshHasNotices || unseenNotices > 0

        return [
            Self.nearbyPeopleActionItem(
                reachableMeshPeerCount: peerListModel.reachableMeshPeerCount,
                bridgedPeerCount: bridgeService.bridgedPeerCount,
                connectedMeshPeerCount: peerListModel.connectedMeshPeerCount,
                isSelected: isSplitLayout && !isPrivateChatOpen && nearbyCockpitMode == .peers,
                palette: palette,
                action: onOpenPeople
            ),
            DuoRailActionItem(
                id: "nearby.walkie",
                systemImage: "radio",
                accessibilityLabel: String(localized: "walkie.accessibility.open", defaultValue: "Open walkie-talkie", comment: "Accessibility label for the header walkie-talkie button"),
                tint: someoneSpeaking ? Color.red : (pttPreferences.liveVoiceEnabled ? palette.accent : palette.secondary),
                isSelected: isSplitLayout && !isPrivateChatOpen && nearbyCockpitMode == .walkieTalkie,
                isPulsing: someoneSpeaking,
                action: onOpenWalkieTalkie
            ),
            DuoRailActionItem(
                id: "nearby.search",
                systemImage: "magnifyingglass",
                accessibilityLabel: String(localized: "chat.search.accessibility", defaultValue: "Search in chat", comment: "Accessibility label for the in-chat search toggle button"),
                tint: search.isPresented ? palette.accent : palette.secondary,
                isSelected: search.isPresented,
                action: onToggleSearch
            ),
            DuoRailActionItem(
                id: "nearby.notices",
                systemImage: hasNotices ? "pin.fill" : "pin",
                accessibilityLabel: String(localized: "content.accessibility.notices", defaultValue: "Notices", comment: "Accessibility label for the notices button"),
                tint: hasNotices ? Color.orange : palette.secondary,
                badgeCount: unseenNotices,
                action: {
                    boardAlertsModel.markSeen(forScopes: [""])
                    appChromeModel.presentNotices()
                }
            )
        ]
    }

    private func placeActions(for channel: GeohashChannel) -> [DuoRailActionItem] {
        let peerCount = peerListModel.visibleGeohashPeerCount
        let peerTint: Color = peerCount > 0 ? palette.locationAccent : palette.secondary
        let isBookmarked = locationChannelsModel.isBookmarked(channel.geohash)

        var items: [DuoRailActionItem] = [
            DuoRailActionItem(
                id: "place.people",
                systemImage: "person.2.fill",
                accessibilityLabel: String(
                    format: String(localized: "content.accessibility.people_count", comment: "Accessibility label announcing number of people in header"),
                    locale: .current,
                    peerCount
                ),
                tint: peerTint,
                countLabel: peerCount,
                action: onOpenPeople
            )
        ]
        if !isSplitLayout {
            items.append(
                DuoRailActionItem(
                    id: "place.search",
                    systemImage: "magnifyingglass",
                    accessibilityLabel: activePlaceMode == .feed
                        ? ChatSearchBar.feedSearchLabel
                        : String(localized: "chat.search.accessibility", defaultValue: "Search in chat", comment: "Accessibility label for the in-chat search toggle button"),
                    tint: search.isPresented ? palette.accent : palette.secondary,
                    isSelected: search.isPresented,
                    action: onToggleSearch
                )
            )
        }
        items.append(
            DuoRailActionItem(
                id: "place.bookmark",
                systemImage: isBookmarked ? "bookmark.fill" : "bookmark",
                accessibilityLabel: String(
                    format: String(localized: "content.accessibility.toggle_bookmark", comment: "Accessibility label for toggling a geohash bookmark"),
                    locale: .current,
                    channel.geohash
                ),
                tint: isBookmarked ? palette.locationAccent : palette.secondary,
                isSelected: isBookmarked,
                action: { locationChannelsModel.toggleBookmark(channel.geohash) }
            )
        )
        items.append(
            DuoRailActionItem(
                id: "place.share",
                systemImage: "square.and.arrow.up",
                accessibilityLabel: String(localized: "channel.share.action", defaultValue: "share channel", comment: "Accessibility label for sharing the active location channel"),
                tint: palette.secondary,
                action: { placeShareRequestToken &+= 1 }
            )
        )
        return items
    }

    private var directoryActions: [DuoRailActionItem] {
        let isFeedMode = placesTabMode == .feed
        var items: [DuoRailActionItem] = [
            Self.placesModeActionItem(
                isFeedMode: isFeedMode,
                palette: palette,
                action: {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        placesTabMode = isFeedMode ? .explore : .feed
                    }
                }
            ),
            DuoRailActionItem(
                id: "places.profile",
                systemImage: profileStore.isPublicHandleEnabled ? "person.crop.circle.fill" : "person.crop.circle",
                accessibilityLabel: String(localized: "public_profile.title", defaultValue: "Identity & Following", comment: "Button opening the Public Handle and Private Following sheet"),
                tint: profileStore.isPublicHandleEnabled ? palette.accent : palette.secondary,
                isSelected: profileStore.isPublicHandleEnabled,
                action: { sheets.showPlacesProfile = true }
            )
        ]
        if !isSplitLayout {
            items.append(
                DuoRailActionItem(
                    id: "places.globe",
                    systemImage: "globe",
                    accessibilityLabel: String(localized: "places.action.pick_on_globe", defaultValue: "Pick a Place on the Globe", comment: "Button to open the 3D globe picker"),
                    tint: palette.locationAccent,
                    action: { sheets.showPlacesGlobePicker = true }
                )
            )
        }
        return items
    }

    private var settingsActions: [DuoRailActionItem] {
        guard !isSplitLayout else { return [] }
        let showingInfo = appInfoSelectedPane == .info
        return [
            Self.settingsPaneActionItem(
                showingInfo: showingInfo,
                palette: palette,
                action: {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        appInfoSelectedPane = showingInfo ? .settings : .info
                    }
                }
            )
        ]
    }

    static func nearbyPeopleAccessibilityValue(
        bridgedPeerCount: Int,
        connectedMeshPeerCount: Int
    ) -> String {
        if bridgedPeerCount > 0 {
            return String(
                format: String(
                    localized: "content.accessibility.bridged_count",
                    defaultValue: "%lld more people across the bridge",
                    comment: "Accessibility value announcing the number of people reachable via the mesh bridge"
                ),
                locale: .current,
                bridgedPeerCount
            )
        }
        return connectedMeshPeerCount > 0
            ? String(localized: "content.accessibility.peers_connected", comment: "Accessibility value when peers are reachable")
            : String(localized: "content.accessibility.peers_none", comment: "Accessibility value when no peers are reachable")
    }

    static func nearbyPeopleActionItem(
        reachableMeshPeerCount: Int,
        bridgedPeerCount: Int,
        connectedMeshPeerCount: Int,
        isSelected: Bool,
        palette: ThemePalette,
        action: @escaping () -> Void
    ) -> DuoRailActionItem {
        let peerCount = reachableMeshPeerCount + bridgedPeerCount
        let peerTint: Color = connectedMeshPeerCount > 0 ? palette.accentBlue : palette.secondary
        return DuoRailActionItem(
            id: "nearby.people",
            systemImage: "antenna.radiowaves.left.and.right",
            accessibilityLabel: String(
                format: String(localized: "content.accessibility.people_count", comment: "Accessibility label announcing number of people in header"),
                locale: .current,
                peerCount
            ),
            accessibilityValue: nearbyPeopleAccessibilityValue(
                bridgedPeerCount: bridgedPeerCount,
                connectedMeshPeerCount: connectedMeshPeerCount
            ),
            tint: peerTint,
            isSelected: isSelected,
            countLabel: peerCount,
            action: action
        )
    }

    static func placesModeActionItem(
        isFeedMode: Bool,
        palette: ThemePalette,
        action: @escaping () -> Void
    ) -> DuoRailActionItem {
        DuoRailActionItem(
            id: "places.mode",
            systemImage: isFeedMode ? "rectangle.stack.fill" : "rectangle.stack",
            accessibilityLabel: String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "Segment label for Home Feed"),
            tint: isFeedMode ? palette.accent : palette.secondary,
            isSelected: isFeedMode,
            action: action
        )
    }

    static func settingsPaneActionItem(
        showingInfo: Bool,
        palette: ThemePalette,
        action: @escaping () -> Void
    ) -> DuoRailActionItem {
        DuoRailActionItem(
            id: "settings.pane",
            systemImage: showingInfo ? "info.circle.fill" : "info.circle",
            accessibilityLabel: String(localized: "app_info.tab.info", defaultValue: "Info", comment: "Title for Info sheet"),
            tint: showingInfo ? palette.accent : palette.secondary,
            isSelected: showingInfo,
            action: action
        )
    }
}
#endif
