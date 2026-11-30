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
                .font(.system(size: 38, weight: .light))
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

/// Trailing pane for the `Nearby` tab on iPhone Duo: a Live Mesh Cockpit that
/// switches cleanly between Nearby Peers, live Canvas Mesh Topology, and an
/// embedded Push-to-Talk Walkie-Talkie radio deck beside `#mesh`.
struct NearbyCockpitPane: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    @Binding var mode: NearbyCockpitMode
    @Binding var showSidebar: Bool
    @Binding var showVerifySheet: Bool
    var voiceRecordingVM: VoiceRecordingViewModel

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
                    refreshToken: peerListModel.reachableMeshPeerCount
                )
            case .walkieTalkie:
                WalkieTalkieSheetView(
                    voiceRecordingVM: voiceRecordingVM,
                    allowsChannelSwitching: true,
                    isEmbedded: true
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        Group {
            if theme.usesGlassChrome {
                bodyContent
                    .safeAreaInset(edge: .top, spacing: 0) {
                        Color.clear.frame(height: ChromeMetrics.barHeight + 10)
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
    @ThemedPalette private var palette

    let channel: GeohashChannel
    let onOpenPeople: () -> Void

    @State private var isSearchPresented = false
    @State private var searchQuery = ""
    @State private var topChromeHeight: CGFloat = ChromeMetrics.barHeight + 10

    var body: some View {
        let header = VStack(spacing: 0) {
            AppTopBar {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(palette.locationAccent)
                    Text(String(localized: "place_feed.mode.feed", defaultValue: "Feed", comment: "Title for the Place Feed pane in Town Square split mode"))
                        .bitchatFont(size: 17, weight: .bold)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)
                    Text(verbatim: "#\(channel.geohash)")
                        .bitchatFont(size: 12, weight: .medium)
                        .foregroundColor(palette.locationAccent)
                        .lineLimit(1)
                }
            } trailing: {
                TopBarIconButton(
                    systemImage: "magnifyingglass",
                    accessibilityLabel: String(localized: "chat.search.accessibility", defaultValue: "Search in chat", comment: "Accessibility label for search toggle button"),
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

                let peerCount = peerListModel.visibleGeohashPeerCount
                Button(action: onOpenPeople) {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 12, weight: .semibold))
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

            if isSearchPresented {
                ChatSearchBar(
                    query: $searchQuery,
                    matchCount: 0,
                    activeMatchIndex: nil,
                    onPrevious: {},
                    onNext: {},
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isSearchPresented = false
                            searchQuery = ""
                        }
                    }
                )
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
                                topChromeHeight = height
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

/// Hosts an open DM or group inline inside iPhone Duo's trailing pane, with its
/// own `NavigationStack` so tapping the peer header pushes `ContactDetailSheet`
/// cleanly inside the trailing column without colliding with the root view.
struct InlinePrivateDetailPane: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels

    @Binding var showSidebar: Bool
    let draftModel: ComposerDraftModel
    @Binding var selectedMessageSender: String?
    @Binding var selectedMessageSenderID: PeerID?
    @Binding var imagePreviewURL: URL?
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var isAtBottomPrivate: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var voiceRecordingVM: VoiceRecordingViewModel
    @Binding var showWalkieTalkieSheet: Bool
    let headerHeight: CGFloat
    let onSendMessage: () -> Void
    @Binding var mediaPickerMode: MediaPickerMode?

    var body: some View {
        NavigationStack {
            ContentPrivateChatSheetView(
                showSidebar: $showSidebar,
                draftModel: draftModel,
                selectedMessageSender: $selectedMessageSender,
                selectedMessageSenderID: $selectedMessageSenderID,
                imagePreviewURL: $imagePreviewURL,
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
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .navigationDestination(isPresented: Binding(
                get: { appChromeModel.showingFingerprintFor != nil && privateConversationModel.selectedPeerID != nil },
                set: { presented in
                    if !presented {
                        appChromeModel.clearFingerprint()
                    }
                }
            )) {
                if let peerID = appChromeModel.showingFingerprintFor,
                   let models = appEnvironmentModels.require("InlinePrivateDetailPane.contactDetail") {
                    ContactDetailSheet(
                        peerID: peerID,
                        conversationPeerID: privateConversationModel.selectedPeerID ?? peerID,
                        imagePreviewURL: $imagePreviewURL
                    )
                    .installAppEnvironment(models)
                    #if os(iOS)
                    .toolbar(.hidden, for: .navigationBar)
                    #endif
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
