//
// DuoSplitComponents.swift
// bitchat
//
// Book-mode trailing pane components for iPhone Duo's tab-native split layout:
// - SplitEmptyDetailView (Chats empty detail prompt)
// - NearbyCockpitPane (Peers | Topology | Walkie-Talkie)
// - PlaceFeedTrailingPane (Place Feed beside live Place Chat)
// - InlinePrivateDetailPane (Inline DM / Group hosted in trailing pane)
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

/// Lightweight themed detail placeholder shown in the Chats trailing pane on
/// iPhone Duo when no DM or group is selected. Never auto-opens a chat, so no
/// accidental read receipts are triggered on unfold.
struct SplitEmptyDetailView: View {
    let onOpenAddFriend: () -> Void
    let onOpenCreateGroup: () -> Void

    @ThemedPalette private var palette

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "bubble.left.and.bubble.right")
                .font(.bitchatSystem(size: 38, weight: .light))
                .foregroundColor(palette.secondary.opacity(0.6))

            Text(
                String(
                    localized: "duo.chats.empty.title",
                    defaultValue: "Select a conversation",
                    comment: "Title in the empty trailing detail pane of Chats on iPhone Duo"
                )
            )
            .bitchatFont(size: 17, weight: .semibold)
            .foregroundColor(palette.primary)

            Text(
                String(
                    localized: "duo.chats.empty.subtitle",
                    defaultValue: "Pick a chat on the left or start a new encrypted conversation.",
                    comment: "Subtitle in the empty trailing detail pane of Chats on iPhone Duo"
                )
            )
            .bitchatFont(size: 13)
            .foregroundColor(palette.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 280)

            HStack(spacing: 10) {
                Button(action: onOpenAddFriend) {
                    Label(
                        String(localized: "friend_invite.tab.add_friend", defaultValue: "Add Friend", comment: "Button to add a friend"),
                        systemImage: "person.badge.plus"
                    )
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.accentForeground)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(palette.accent)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onOpenCreateGroup) {
                    Label(
                        String(localized: "groups.create.title", defaultValue: "New Group", comment: "Button to create a group"),
                        systemImage: "person.3.fill"
                    )
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(palette.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(palette.cardBackground)
                    .overlay(Capsule().stroke(palette.cardBorder, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if os(iOS)
/// Descriptor for one contextual action rendered inside iPhone Duo's system
/// vertical bar rail (placed directly beneath the vertical clock & status dial).
struct DuoRailActionItem: Identifiable {
    let id: String
    let systemImage: String
    let accessibilityLabel: String
    var accessibilityValue: String = ""
    var tint: Color? = nil
    var isSelected: Bool = false
    var badgeCount: Int = 0
    /// Optional compact numeric count stacked beneath the glyph (e.g. live BLE
    /// or geohash peer count, monospaced so live ticks never jitter).
    var countLabel: Int? = nil
    var isPulsing: Bool = false
    let action: () -> Void
}

/// Vertical chrome rail hosted inside iPhone Duo's 84pt system vertical bar
/// column (`toolbarVerticalEdge`). Places contextual tab actions right below
/// the vertical status dial and a thumb-reachable 4-tab vertical capsule at
/// the bottom corner — matching native Duo apps (Files, Contacts, Messages)
/// in Liquid Glass and preserving Matrix's terminal styling.
struct DuoVerticalRail<Tab: Hashable>: View {
    let layout: DuoVerticalRailLayout
    let currentTab: Tab
    let navItems: [SectionNavItem<Tab>]
    let actions: [DuoRailActionItem]
    let onSelectTab: (Tab) -> Void
    let onTripleTapPanic: () -> Void

    @ThemedPalette private var palette

    private var buttonSize: CGFloat { DuoVerticalRailLayout.buttonSize }

    var body: some View {
        GeometryReader { proxy in
            let availableHeight = max(0, proxy.size.height - layout.topClearance - layout.bottomPadding)
            let hasActions = !actions.isEmpty
            let showsTabs = DuoVerticalRailLayout.showsTabSwitcher(
                availableHeight: availableHeight,
                tabCount: navItems.count,
                hasActions: hasActions,
                buttonSize: buttonSize
            )
            let showsActions = hasActions && availableHeight >= DuoVerticalRailLayout.minimumActionsCapsuleHeight

            VStack(spacing: 0) {
                Color.clear
                    .frame(height: layout.topClearance)
                    .allowsHitTesting(false)

                if showsActions {
                    actionsCapsule(
                        maxHeight: DuoVerticalRailLayout.actionsMaxHeight(
                            availableHeight: availableHeight,
                            tabCount: navItems.count,
                            showsTabs: showsTabs,
                            buttonSize: buttonSize
                        )
                    )
                }

                Spacer(minLength: (showsActions && showsTabs) ? DuoVerticalRailLayout.minimumCapsuleGap : 0)

                if showsTabs {
                    tabSwitcherCapsule
                }
            }
            .padding(.leading, layout.leadingPadding)
            .padding(.trailing, layout.trailingPadding)
            .padding(.bottom, layout.bottomPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: layout.width)
    }

    @ViewBuilder
    private func actionsCapsule(maxHeight: CGFloat) -> some View {
        let stack = VStack(spacing: 2) {
            ForEach(actions) { item in
                actionButton(item)
            }
        }
        .padding(4)
        .frame(width: DuoVerticalRailLayout.capsuleWidth)
        .themedVerticalRailCapsule()

        if DuoVerticalRailLayout.capsuleHeight(itemCount: actions.count, buttonSize: buttonSize) > maxHeight {
            ScrollView(.vertical, showsIndicators: false) {
                stack
            }
            .frame(maxHeight: maxHeight)
        } else {
            stack
        }
    }

    private func actionButton(_ item: DuoRailActionItem) -> some View {
        let foreground = item.tint ?? (item.isSelected ? palette.accent : palette.primary)
        return Button(action: item.action) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let count = item.countLabel {
                        VStack(spacing: 1) {
                            Image(systemName: item.systemImage)
                                .font(.bitchatSystem(size: 13, weight: .semibold))
                            Text(count, format: .number)
                                .bitchatFont(size: 10, weight: .bold)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .foregroundColor(foreground)
                        .frame(width: buttonSize, height: buttonSize)
                        .background(
                            Circle()
                                .fill(count > 0 ? foreground.opacity(0.16) : Color.clear)
                        )
                        .transaction { tx in
                            tx.animation = nil
                        }
                    } else {
                        Image(systemName: item.systemImage)
                            .font(.bitchatSystem(size: 17, weight: item.isSelected ? .semibold : .medium))
                            .foregroundColor(foreground)
                            .frame(width: buttonSize, height: buttonSize)
                            .background(
                                Circle()
                                    .fill(item.isSelected ? foreground.opacity(0.18) : Color.clear)
                            )
                    }
                }
                .modifier(PulsingOpacityModifier(active: item.isPulsing))

                if item.badgeCount > 0 {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                        .offset(x: -5, y: 6)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.accessibilityLabel)
        .accessibilityValue(
            !item.accessibilityValue.isEmpty
                ? item.accessibilityValue
                : (item.badgeCount > 0 ? "\(item.badgeCount)" : "")
        )
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
    }

    private var tabSwitcherCapsule: some View {
        VStack(spacing: 2) {
            ForEach(navItems) { item in
                let isSelected = item.tab == currentTab
                Button {
                    onSelectTab(item.tab)
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: item.systemImage)
                            .font(.bitchatSystem(size: 17, weight: isSelected ? .semibold : .medium))
                            .foregroundColor(isSelected ? palette.accentForeground : palette.secondary)
                            .frame(width: buttonSize, height: buttonSize)
                            .background(
                                Circle()
                                    .fill(isSelected ? palette.accent : Color.clear)
                            )

                        if item.showsAlertDot && !isSelected {
                            Circle()
                                .fill(palette.alertRed)
                                .frame(width: 7, height: 7)
                                .offset(x: -6, y: 7)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityValue(
                    item.showsAlertDot && !isSelected
                        ? String(localized: "content.accessibility.unread", defaultValue: "Unread", comment: "Accessibility value announcing unread activity on a navigation tab")
                        : ""
                )
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier(item.accessibilityID ?? "bitchat.nav.tab.\(item.title.lowercased())")
            }
        }
        .padding(4)
        .frame(width: DuoVerticalRailLayout.capsuleWidth)
        .themedVerticalRailCapsule()
        .stealthTripleTapPanicWipe(action: onTripleTapPanic)
    }
}
#endif

/// Trailing pane for the `Nearby` tab on iPhone Duo: a Live Mesh Cockpit that
/// switches cleanly between Nearby Peers, live Canvas Mesh Topology, and an
/// embedded Push-to-Talk Walkie-Talkie radio deck beside `#mesh`.
struct NearbyCockpitPane: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.appTheme) private var theme
    @ScaledMetric(relativeTo: .body) private var topBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette private var palette

    @Binding var mode: NearbyCockpitMode
    @Binding var showSidebar: Bool
    @Binding var showVerifySheet: Bool
    var voiceRecordingVM: VoiceRecordingViewModel
    @State private var topologyRefreshNonce = 0

    var body: some View {
        let topBar = AppTopBar {
            Picker(
                String(localized: "duo.nearby.cockpit_picker", defaultValue: "Mesh Cockpit", comment: "Picker switching Nearby trailing pane between Peers, Topology, and Walkie-Talkie"),
                selection: $mode
            ) {
                Text(String(localized: "content.header.people", defaultValue: "People", comment: "Nearby cockpit tab for nearby peers")).tag(NearbyCockpitMode.peers)
                Text(String(localized: "duo.nearby.mode.topology", defaultValue: "Topology", comment: "Nearby cockpit tab for mesh topology graph")).tag(NearbyCockpitMode.topology)
                Text(String(localized: "duo.nearby.mode.walkie", defaultValue: "Walkie", comment: "Nearby cockpit tab for live walkie-talkie")).tag(NearbyCockpitMode.walkieTalkie)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 250)
        } trailing: {
            if mode == .peers {
                TopBarIconButton(
                    systemImage: "qrcode",
                    accessibilityLabel: String(localized: "content.accessibility.verification", comment: "Accessibility label for the verification QR button"),
                    action: { showVerifySheet = true }
                )
            } else if mode == .topology {
                TopBarIconButton(
                    systemImage: "arrow.clockwise",
                    accessibilityLabel: String(localized: "topology.refresh", defaultValue: "Refresh", comment: "Refresh mesh topology"),
                    color: palette.secondary,
                    action: { topologyRefreshNonce &+= 1 }
                )
            }
        }

        let bodyContent = Group {
            switch mode {
            case .peers:
                ContentPeopleListView(
                    showSidebar: $showSidebar,
                    showVerifySheet: $showVerifySheet,
                    isEmbedded: true
                )
            case .topology:
                MeshTopologyView(
                    provider: { appChromeModel.meshTopologyDisplayModel() },
                    isEmbedded: true,
                    showsEmbeddedRefreshButton: false,
                    refreshToken: peerListModel.reachableMeshPeerCount &+ topologyRefreshNonce
                )
            case .walkieTalkie:
                WalkieTalkieSheetView(
                    voiceRecordingVM: voiceRecordingVM,
                    allowsChannelSwitching: true,
                    isEmbedded: true,
                    services: appEnvironmentModels?.viewServices
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        Group {
            if theme.usesGlassChrome {
                bodyContent
                    .safeAreaInset(edge: .top, spacing: 0) {
                        Color.clear.frame(height: topBarHeight + 10)
                    }
                    .overlay(alignment: .top) { topBar }
            } else {
                VStack(spacing: 0) {
                    topBar
                    bodyContent
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Trailing pane for an active Place room in iPhone Duo's Town Square split:
/// pairs the persistent Place Feed beside the live Place Chat across the hinge.
struct PlaceFeedTrailingPane: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(\.appTheme) private var theme
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @ScaledMetric(relativeTo: .body) private var scaledTopBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette private var palette

    let channel: GeohashChannel
    let onOpenPeople: () -> Void

    @State private var isSearchPresented = false
    @State private var searchQuery = ""
    @State private var measuredTopChromeHeight: CGFloat?

    private var topChromeHeight: CGFloat {
        measuredTopChromeHeight ?? (scaledTopBarHeight + 10)
    }

    var body: some View {
        let header = VStack(spacing: 0) {
            AppTopBar {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack.fill")
                        .font(.bitchatSystem(size: 13, weight: .semibold))
                        .foregroundColor(palette.locationAccent)
                    Text(String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "Title for the Place Feed pane in Town Square split mode"))
                        .bitchatFont(size: 17, weight: .bold)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)
                    if !usesVerticalChromeRail {
                        Text(verbatim: "#\(channel.geohash)")
                            .bitchatFont(size: 12, weight: .medium)
                            .foregroundColor(palette.locationAccent)
                            .lineLimit(1)
                    }
                }
            } trailing: {
                TopBarIconButton(
                    systemImage: "magnifyingglass",
                    accessibilityLabel: ChatSearchBar.feedSearchLabel,
                    color: isSearchPresented ? palette.accent : palette.secondary,
                    action: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isSearchPresented.toggle()
                            if !isSearchPresented {
                                searchQuery = ""
                            }
                        }
                    }
                )

                if !usesVerticalChromeRail {
                    let peerCount = peerListModel.visibleGeohashPeerCount
                    Button(action: onOpenPeople) {
                        HStack(spacing: 4) {
                            Image(systemName: "person.2.fill")
                                .font(.bitchatSystem(size: 12, weight: .semibold))
                            Text(peerCount, format: .number)
                                .bitchatFont(size: 12, weight: .semibold)
                        }
                        .foregroundColor(palette.locationAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.locationAccent.opacity(0.14))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        String(
                            format: String(localized: "content.accessibility.people_count", comment: "Accessibility label announcing number of people in header"),
                            locale: .current,
                            peerCount
                        )
                    )
                }
            }

            if isSearchPresented {
                ChatSearchBar.feedFilter(query: $searchQuery) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isSearchPresented = false
                        searchQuery = ""
                    }
                }
            }
        }

        Group {
            if theme.usesGlassChrome {
                PlaceFeedView(
                    channel: channel,
                    senderNickname: appChromeModel.nickname,
                    board: appChromeModel.boardManager,
                    isTeleported: locationChannelsModel.teleported,
                    searchQuery: isSearchPresented ? searchQuery : "",
                    topContentInset: topChromeHeight,
                    usesOverlayChrome: true
                )
                .overlay(alignment: .top) {
                    header
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if abs(topChromeHeight - height) > 0.5 {
                                measuredTopChromeHeight = height
                            }
                        }
                }
            } else {
                VStack(spacing: 0) {
                    header
                    PlaceFeedView(
                        channel: channel,
                        senderNickname: appChromeModel.nickname,
                        board: appChromeModel.boardManager,
                        isTeleported: locationChannelsModel.teleported,
                        searchQuery: isSearchPresented ? searchQuery : "",
                        topContentInset: 0,
                        usesOverlayChrome: false
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: channel.geohash) {
            isSearchPresented = false
            searchQuery = ""
        }
    }
}

/// Hosts an open DM or group inline inside iPhone Duo's trailing pane.
/// Contact detail is presented as a modal sheet by `ContentView`.
struct InlinePrivateDetailPane: View {
    @Binding var showSidebar: Bool
    let draftModel: ComposerDraftModel
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var isAtBottomPrivate: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var voiceRecordingVM: VoiceRecordingViewModel
    @Binding var showWalkieTalkieSheet: Bool
    let headerHeight: CGFloat
    let onSendMessage: () -> Void
    @Binding var mediaPickerMode: MediaPickerMode?

    var body: some View {
        ContentPrivateChatSheetView(
            showSidebar: $showSidebar,
            draftModel: draftModel,
            windowCountPrivate: $windowCountPrivate,
            isAtBottomPrivate: $isAtBottomPrivate,
            isTextFieldFocused: isTextFieldFocused,
            voiceRecordingVM: voiceRecordingVM,
            showWalkieTalkieSheet: $showWalkieTalkieSheet,
            headerHeight: headerHeight,
            onSendMessage: onSendMessage,
            mediaPickerMode: $mediaPickerMode,
            isInline: true
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
