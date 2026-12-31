//
// ContentHeaderView.swift
// bitchat
//
// Unified top bar for the Nearby (#mesh) room and active Place rooms, built on
// AppTopBar so all three root tabs share identical height, spacing, and style.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct ContentHeaderView: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(BoardAlertsModel.self) private var boardAlertsModel
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.appTheme) private var theme
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @ThemedPalette private var palette

    private var bridgeService: BridgeService { viewServices.bridgeService }
    private var pttPreferences: PTTPreferences { viewServices.pttPreferences }

    @Binding var showSidebar: Bool

    var navItems: [SectionNavItem<AppRootTab>] = []
    var onSelectTab: ((AppRootTab) -> Void)? = nil
    var onBack: (() -> Void)? = nil
    var placeTitle: String? = nil
    var placeMode: Binding<PlaceRoomMode>? = nil
    var isSearchActive: Bool = false
    var onToggleSearch: (() -> Void)? = nil
    var onOpenWalkieTalkie: (() -> Void)? = nil
    var onPeopleTap: (() -> Void)? = nil
    #if os(iOS)
    var shareRequestToken: Int = 0
    #endif

    @State private var pendingShareGeohash: String?
    @State private var showSharePrecisionWarning = false
    @State private var activeSharePayload: ChannelSharePayload?

    private var showBridgedPeerCount: Bool {
        if case .location = locationChannelsModel.selectedChannel { return false }
        return bridgeService.bridgedPeerCount > 0
    }

    var body: some View {
        @Bindable var chrome = appChromeModel
        let countAndColor = channelPeopleCountAndColor()
        let headerCountColor = countAndColor.1
        let headerOtherPeersCount: Int = {
            if case .location = locationChannelsModel.selectedChannel {
                return peerListModel.visibleGeohashPeerCount
            }
            return countAndColor.0 + bridgeService.bridgedPeerCount
        }()

        Group {
            if usesVerticalChromeRail && onBack == nil {
                CompactRailTitleHeader(
                    title: String(localized: "tab.nearby", defaultValue: "Nearby", comment: "Header title for the Nearby mesh tab"),
                    subtitle: "#mesh",
                    titleSize: 20
                )
                .background {
                    if theme.usesGlassChrome {
                        LinearGradient(
                            colors: [palette.background.opacity(0.92), palette.background.opacity(0.65), palette.background.opacity(0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        palette.background.opacity(0.95)
                    }
                }
            } else {
                AppTopBar {
                    if let onBack {
                        Button(action: onBack) {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.left")
                                    .font(.bitchatSystem(size: ChromeMetrics.backChevronSize, weight: .semibold))
                                    .flipsForRightToLeftLayoutDirection(true)
                                    .frame(width: 28, height: ChromeMetrics.iconTapSize)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(placeTitle ?? String(localized: "tab.places", defaultValue: "Places", comment: "Back label to Places directory"))
                                        .bitchatFont(size: 17, weight: .bold)
                                        .lineLimit(1)
                                    if case .location(let channel) = locationChannelsModel.selectedChannel {
                                        Text(verbatim: "#\(channel.geohash)")
                                            .bitchatFont(size: 11)
                                            .foregroundColor(palette.locationAccent)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .foregroundColor(palette.primary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .layoutPriority(2)
                        .accessibilityIdentifier("bitchat.header.back")
                    } else {
                        if !navItems.isEmpty, let onSelectTab {
                            SectionNavMenu(
                                currentTab: .nearby,
                                items: navItems,
                                onSelect: onSelectTab
                            )
                            .layoutPriority(2)
                        } else {
                            Text(String(localized: "tab.nearby", defaultValue: "Nearby", comment: "Header title for the Nearby mesh tab"))
                                .bitchatFont(size: 19, weight: .bold)
                                .lineLimit(1)
                                .foregroundColor(palette.primary)
                                .layoutPriority(2)
                                .accessibilityIdentifier("bitchat.header.channel_title")
                        }
                    }
                } trailing: {
                    if onBack == nil && !usesVerticalChromeRail {
                        Button {
                            if let onPeopleTap {
                                onPeopleTap()
                            } else {
                                withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                                    showSidebar.toggle()
                                }
                            }
                        } label: {
                            StablePeerCountPill(
                                icon: "antenna.radiowaves.left.and.right",
                                count: headerOtherPeersCount,
                                tint: headerCountColor
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 2)
                        .accessibilityLabel(
                            String(
                                format: String(localized: "content.accessibility.people_count", comment: "Accessibility label announcing number of people in header"),
                                locale: .current,
                                headerOtherPeersCount
                            )
                        )
                        .accessibilityValue(
                            showBridgedPeerCount
                            ? String(
                                format: String(localized: "content.accessibility.bridged_count", defaultValue: "%lld more people across the bridge", comment: "Accessibility value announcing the number of people reachable via the mesh bridge"),
                                locale: .current,
                                bridgeService.bridgedPeerCount
                            )
                            : (headerPeersReachable
                                ? String(localized: "content.accessibility.peers_connected", comment: "Accessibility value when peers are reachable")
                                : String(localized: "content.accessibility.peers_none", comment: "Accessibility value when no peers are reachable"))
                        )
                        .accessibilityIdentifier("bitchat.header.people")
                    }

                    if !usesVerticalChromeRail,
                       let onOpenWalkieTalkie,
                       case .mesh = locationChannelsModel.selectedChannel {
                        let someoneSpeaking = conversationUIModel.activeLiveVoiceTalker != nil
                        TopBarIconButton(
                            systemImage: "radio",
                            accessibilityLabel: String(localized: "walkie.accessibility.open", defaultValue: "Open walkie-talkie", comment: "Accessibility label for the header walkie-talkie button"),
                            color: someoneSpeaking ? Color.red : (pttPreferences.liveVoiceEnabled ? palette.accent : palette.secondary),
                            action: onOpenWalkieTalkie
                        )
                        .modifier(PulsingOpacityModifier(active: someoneSpeaking))
                        .accessibilityIdentifier("bitchat.header.walkie_talkie")
                    }

                    if let placeMode {
                        placeModeToggle(selection: placeMode)
                    }

                    // In vertical-rail mode, folded Place rooms place search in the
                    // rail; unfolded Town Square keeps search in each pane's bar so
                    // chat search and feed search stay clearly scoped.
                    if let onToggleSearch, (!usesVerticalChromeRail || placeMode == nil) {
                        TopBarIconButton(
                            systemImage: "magnifyingglass",
                            accessibilityLabel: placeMode?.wrappedValue == .feed
                                ? ChatSearchBar.feedSearchLabel
                                : String(localized: "chat.search.accessibility", defaultValue: "Search in chat", comment: "Accessibility label for the in-chat search toggle button"),
                            color: isSearchActive ? palette.accent : palette.secondary,
                            action: onToggleSearch
                        )
                        .accessibilityIdentifier("bitchat.header.search")
                    }

                    if !usesVerticalChromeRail,
                       case .location(let channel) = locationChannelsModel.selectedChannel {
                        if placeMode != nil {
                            Menu {
                                Button {
                                    locationChannelsModel.toggleBookmark(channel.geohash)
                                } label: {
                                    Label(
                                        String(
                                            format: String(localized: "content.accessibility.toggle_bookmark", comment: "Accessibility label for toggling a geohash bookmark"),
                                            locale: .current,
                                            channel.geohash
                                        ),
                                        systemImage: locationChannelsModel.isBookmarked(channel.geohash) ? "bookmark.fill" : "bookmark"
                                    )
                                }
                                Button {
                                    requestHeaderShare(forGeohash: channel.geohash)
                                } label: {
                                    Label(
                                        String(localized: "channel.share.action", defaultValue: "share channel", comment: "Accessibility label for sharing the active location channel"),
                                        systemImage: "square.and.arrow.up"
                                    )
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.bitchatSystem(size: ChromeMetrics.iconSize, weight: .medium))
                                    .foregroundColor(locationChannelsModel.isBookmarked(channel.geohash) ? palette.locationAccent : palette.secondary)
                                    .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
                                    .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(localized: "content.accessibility.channel_actions", defaultValue: "Channel actions", comment: "Accessibility label for the channel actions menu"))
                            .accessibilityIdentifier("bitchat.header.channel_actions")
                        } else {
                            TopBarIconButton(
                                systemImage: locationChannelsModel.isBookmarked(channel.geohash) ? "bookmark.fill" : "bookmark",
                                accessibilityLabel: String(
                                    format: String(localized: "content.accessibility.toggle_bookmark", comment: "Accessibility label for toggling a geohash bookmark"),
                                    locale: .current,
                                    channel.geohash
                                ),
                                color: locationChannelsModel.isBookmarked(channel.geohash) ? palette.locationAccent : palette.secondary,
                                action: { locationChannelsModel.toggleBookmark(channel.geohash) }
                            )
                            .accessibilityIdentifier("bitchat.header.bookmark")

                            TopBarIconButton(
                                systemImage: "square.and.arrow.up",
                                accessibilityLabel: String(localized: "channel.share.action", defaultValue: "share channel", comment: "Accessibility label for sharing the active location channel"),
                                color: palette.secondary,
                                action: { requestHeaderShare(forGeohash: channel.geohash) }
                            )
                            .accessibilityIdentifier("bitchat.header.share")
                        }
                    }

                    if !usesVerticalChromeRail,
                       case .mesh = locationChannelsModel.selectedChannel {
                        TopBarIconButton(
                            systemImage: "qrcode",
                            accessibilityLabel: String(localized: "nearby_invite.title", defaultValue: "Invite Nearby", comment: "Accessibility label for the Nearby App Clip QR button"),
                            color: palette.secondary,
                            action: {
                                appChromeModel.isNearbyInviteSheetPresented = true
                            }
                        )
                        .accessibilityIdentifier("bitchat.header.invite_nearby")

                        let hasNotices = meshHasNotices || unseenMeshNoticesCount > 0
                        TopBarIconButton(
                            systemImage: hasNotices ? "pin.fill" : "pin",
                            accessibilityLabel: String(localized: "content.accessibility.notices", defaultValue: "Notices", comment: "Accessibility label for the notices button"),
                            color: hasNotices ? Color.orange : palette.secondary,
                            badgeCount: unseenMeshNoticesCount,
                            action: {
                                boardAlertsModel.markSeen(forScopes: [""])
                                appChromeModel.presentNotices()
                            }
                        )
                        .accessibilityIdentifier("bitchat.header.notices")
                    }

                    if !usesVerticalChromeRail,
                       case .location = locationChannelsModel.selectedChannel {
                        Button {
                            if let onPeopleTap {
                                onPeopleTap()
                            } else {
                                withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                                    showSidebar.toggle()
                                }
                            }
                        } label: {
                            StablePeerCountPill(
                                icon: "person.2.fill",
                                count: headerOtherPeersCount,
                                tint: headerCountColor
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 2)
                        .accessibilityLabel(
                            String(
                                format: String(localized: "content.accessibility.people_count", comment: "Accessibility label announcing number of people in header"),
                                locale: .current,
                                headerOtherPeersCount
                            )
                        )
                        .accessibilityIdentifier("bitchat.header.people")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bitchat.header.bar")
        #if os(iOS)
        .onChange(of: shareRequestToken) { _, _ in
            if case .location(let channel) = locationChannelsModel.selectedChannel {
                requestHeaderShare(forGeohash: channel.geohash)
            }
        }
        #endif
        .sheet(isPresented: $chrome.isNoticesSheetPresented) {
            NoticesView(
                senderNickname: appChromeModel.nickname,
                board: appChromeModel.boardManager
            )
        }
        .sheet(isPresented: $chrome.isNearbyInviteSheetPresented) {
            NearbyInviteSheet()
        }
        .onAppear {
            locationChannelsModel.refreshMeshChannelsIfNeeded()
        }
        .onChange(of: locationChannelsModel.selectedChannel) {
            locationChannelsModel.refreshMeshChannelsIfNeeded()
        }
        .onChange(of: locationChannelsModel.permissionState) {
            locationChannelsModel.refreshMeshChannelsIfNeeded()
        }
        .alert(String(localized: "content.alert.screenshot.title"), isPresented: $chrome.showScreenshotPrivacyWarning) {
            Button(String(localized: "common.ok"), role: .cancel) {}
        } message: {
            Text(String(localized: "content.alert.screenshot.message"))
        }
        .alert(
            String(localized: "channel.share.precision_warning.title", defaultValue: "Share a precise location channel?", comment: "Title of the confirmation before sharing a neighborhood-or-finer geohash invite"),
            isPresented: $showSharePrecisionWarning
        ) {
            Button(String(localized: "channel.share.precision_warning.confirm", defaultValue: "Share Anyway", comment: "Confirms sharing a fine-precision location channel after the OpSec warning")) {
                if let gh = pendingShareGeohash {
                    activeSharePayload = ChannelSharePayload(text: ChannelShare.payload(forGeohash: gh))
                }
                pendingShareGeohash = nil
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                pendingShareGeohash = nil
            }
        } message: {
            Text(String(localized: "channel.share.precision_warning.message", defaultValue: "This channel covers a small area. An invite sent over SMS or iMessage is visible to the carrier and both handsets — it discloses interest in that place, not only that someone uses BitChat.", comment: "Body of the confirmation before sharing a fine-precision geohash invite"))
        }
        .sheet(item: $activeSharePayload) { payload in
            ShareActivityView(text: payload.text)
        }
        .stealthTripleTapPanicWipe {
            appChromeModel.requestPanicWipe()
        }
    }

    private func placeModeToggle(selection: Binding<PlaceRoomMode>) -> some View {
        HStack(spacing: 2) {
            ForEach(PlaceRoomMode.allCases) { mode in
                let isSelected = selection.wrappedValue == mode
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selection.wrappedValue = mode
                    }
                } label: {
                    Text(
                        mode == .chat
                            ? String(localized: "place_feed.mode.chat", defaultValue: "Chat", comment: "Segment label for real-time chat inside a Place room")
                            : String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "Segment label for the persistent Place Feed inside a Place room")
                    )
                    .bitchatFont(size: 12, weight: isSelected ? .semibold : .medium)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(isSelected ? palette.accent : Color.clear)
                    .foregroundColor(isSelected ? palette.accentForeground : palette.secondary)
                    .clipShape(Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("bitchat.header.place_mode.\(mode == .chat ? "chat" : "feed")")
            }
        }
        .padding(2)
        .background(palette.cardBackground)
        .overlay(
            Capsule().stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "place_feed.accessibility.mode_picker", defaultValue: "Place view mode", comment: "Accessibility label for the Chat / Feed mode switcher in a Place room"))
    }

    private func requestHeaderShare(forGeohash geohash: String) {
        if ChannelShare.shouldWarn(forGeohash: geohash) {
            pendingShareGeohash = geohash
            showSharePrecisionWarning = true
        } else {
            activeSharePayload = ChannelSharePayload(text: ChannelShare.payload(forGeohash: geohash))
        }
    }
}

private extension ContentHeaderView {
    var meshHasNotices: Bool {
        let nowMs = UInt64(max(0, Date().timeIntervalSince1970) * 1000)
        return viewServices.boardStore.postsSnapshot.contains { $0.geohash.isEmpty && $0.expiresAt > nowMs }
    }

    var unseenMeshNoticesCount: Int {
        boardAlertsModel.unseenCount(forGeohash: "")
    }

    var headerPeersReachable: Bool {
        switch locationChannelsModel.selectedChannel {
        case .location:
            return peerListModel.visibleGeohashPeerCount > 0
        case .mesh:
            return peerListModel.connectedMeshPeerCount > 0
        }
    }

    func channelPeopleCountAndColor() -> (Int, Color) {
        switch locationChannelsModel.selectedChannel {
        case .location:
            let count = peerListModel.visibleGeohashPeerCount
            return (count, count > 0 ? palette.locationAccent : palette.secondary)
        case .mesh:
            let count = peerListModel.reachableMeshPeerCount
            let color: Color = peerListModel.connectedMeshPeerCount > 0 ? palette.accentBlue : palette.secondary
            return (count, color)
        }
    }
}

#if os(iOS)
extension ContentHeaderView {
    func shareRequestToken(_ token: Int) -> ContentHeaderView {
        var copy = self
        copy.shareRequestToken = token
        return copy
    }
}
#endif
