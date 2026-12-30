//
// ContentView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import BitFoundation

/// Extracted from `ContentView.body` to keep SwiftUI modifier chains shallow
/// for fast type-checking across Xcode toolchains.
private struct NotificationRoutingObserversModifier: ViewModifier {
    let appChromeModel: AppChromeModel
    @Binding var selectedTab: AppRootTab
    @Binding var showWalkieTalkieSheet: Bool
    @Binding var isImagePreviewPresented: Bool
    let activePlaceChannel: GeohashChannel?
    @Binding var activePlaceMode: PlaceRoomMode
    let onSyncViewingState: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: appChromeModel.requestedRootTab, initial: true) { _, _ in
                guard let target = appChromeModel.consumeRequestedRootTab() else { return }
                selectedTab = target
            }
            .onChange(of: appChromeModel.dismissWalkieTalkieToken) { _, _ in
                if showWalkieTalkieSheet {
                    showWalkieTalkieSheet = false
                }
                if isImagePreviewPresented {
                    isImagePreviewPresented = false
                }
            }
            .onChange(of: appChromeModel.requestPlaceChatModeToken) { _, _ in
                if activePlaceMode != .chat {
                    activePlaceMode = .chat
                }
            }
            .onChange(of: activePlaceMode) { _, _ in
                onSyncViewingState()
            }
            .onChange(of: activePlaceChannel) { _, _ in
                onSyncViewingState()
            }
    }
}

@MainActor
struct ContentView: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PublicChatModel.self) private var publicChatModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(PrivateInboxModel.self) private var privateInboxModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(SharedContentImportModel.self) private var sharedContentImportModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels

    @State private var voiceRecordingVM = VoiceRecordingViewModel()
    @State private var draftModel = ComposerDraftModel()
    @FocusState private var isTextFieldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.usesVerticalChromeRail) private var inheritedUsesVerticalChromeRail
    @Environment(\.verticalRailLayoutOverride) private var verticalRailLayoutOverride
    @State private var activeVerticalRailLayout: DuoVerticalRailLayout? = nil
    @State private var placeShareRequestToken = 0
    #endif
    @State private var selectedTab: AppRootTab
    @State private var activePlaceChannel: GeohashChannel? = nil
    @State private var activePlaceTitle: String? = nil
    @State private var activePlaceMode: PlaceRoomMode = .chat
    @State private var placesTabMode: PlacesTabMode = .explore
    @State private var isSplitLayout = false
    @State private var nearbyCockpitMode: NearbyCockpitMode = .peers
    @State private var sheets = ContentSheetState()
    @State private var publicSearch = PublicChatSearch()
    @State private var publicViewport = PublicTimelineViewport()
    @State private var isAtBottomPrivate = true
    @ScaledMetric(relativeTo: .body) private var headerHeight: CGFloat = 44
    @State private var windowCountPrivate: [PeerID: Int] = [:]

    private let shouldPersistSelection: Bool

    #if os(iOS)
    init(initialTab: AppRootTab? = nil, initialPlaceChannel: GeohashChannel? = nil) {
        self.shouldPersistSelection = (initialTab == nil)
        _selectedTab = State(initialValue: initialTab ?? AppRootTab.persisted())
        _activePlaceChannel = State(initialValue: initialPlaceChannel)
    }
    #else
    init(initialTab: AppRootTab? = nil) {
        self.shouldPersistSelection = (initialTab == nil)
        _selectedTab = State(initialValue: initialTab ?? AppRootTab.persisted())
    }
    #endif

    @ThemedPalette private var palette

    private var selectedPrivatePeerID: PeerID? {
        privateConversationModel.selectedPeerID
    }

    private var sharedContentDestination: SharedContentDestination {
        SharedContentDestination.resolve(
            selectedPrivatePeerID: selectedPrivatePeerID,
            privateDisplayName: privateConversationModel.selectedHeaderState?.displayName,
            activeChannel: locationChannelsModel.selectedChannel
        )
    }

    private func applyConfirmedShareImport(_ importedText: String) {
        // Ensure the target composer is visible when the user confirmed
        // a share handoff from Chats, Settings, or the People list with no DM open.
        if selectedPrivatePeerID == nil {
            sheets.showSidebar = false
            switch locationChannelsModel.selectedChannel {
            case .location(let channel):
                activePlaceChannel = channel
                selectedTab = .places
            case .mesh:
                selectedTab = .nearby
            }
        }
        // Replacing is deliberate and called out in the prompt. It
        // avoids combining a stale draft from another conversation
        // with newly shared content.
        draftModel.replaceText(importedText)
        isTextFieldFocused = true
    }

    var body: some View {
        adaptiveRootContainer
            .environment(\.composerDraftModel, draftModel)
            .onAppear { [appEnvironmentModels, voiceRecordingVM, draftModel] in
                let requiredModels = appEnvironmentModels.require("ContentView.onAppear")
                let uiModel = requiredModels?.conversationUIModel
                let viewServices = requiredModels?.viewServices
                uiModel?.setCurrentColorScheme(colorScheme)
                uiModel?.setCurrentTheme(appTheme)
                voiceRecordingVM.targetSessionProvider = { [weak uiModel] target in
                    uiModel?.makeVoiceCaptureSession(for: target) ?? VoiceNoteCaptureSession()
                }
                uiModel?.setVoiceCapturePanicHandler({ [weak voiceRecordingVM] in
                    voiceRecordingVM?.panicWipe()
                }, id: draftModel.id)
                #if os(iOS)
                appChromeModel.setSplitLayoutScreenshotProbe {
                    isSplitLayout ? (selectedTab == .places) : nil
                }
                if let systemPTT = viewServices?.systemPTTChannelManager {
                    systemPTT.warmUpIfNeeded()
                    Self.bindSystemPTTCallbacks(
                        on: systemPTT,
                        voiceRecordingVM: voiceRecordingVM,
                        uiModel: uiModel
                    )
                }
                #endif
                appChromeModel.setPanicPreparation({ [weak voiceRecordingVM, weak draftModel, viewServices] in
                    Self.prepareForPanic(
                        voiceRecordingVM: voiceRecordingVM,
                        draftModel: draftModel,
                        leaveSystemPTTChannel: {
                            #if os(iOS)
                            viewServices?.systemPTTChannelManager.leaveCurrentChannel(abortActiveCapture: true)
                            #endif
                        },
                        clearImagePreview: { sheets.isImagePreviewPresented = false },
                        // `ContentPresentationModifier` drops its pending
                        // contact-sheet conversation on `panicResetToken`.
                        clearRootModals: {
                            sheets.showSidebar = false
                            sheets.showWalkieTalkie = false
                            sheets.showPlacePeople = false
                            sheets.showAddFriend = false
                            sheets.showCreateGroup = false
                            sheets.showCockpitVerification = false
                            sheets.mediaPickerMode = nil
                        }
                    )
                }, id: draftModel.id)
                appChromeModel.setLocalMediaWipePreparation({ [weak voiceRecordingVM] in
                    Self.prepareForLocalMediaWipe(voiceRecordingVM: voiceRecordingVM)
                }, id: draftModel.id)
                privateConversationModel.bindComposerDraft(draftModel)
                #if os(macOS)
                DispatchQueue.main.async {
                    isTextFieldFocused = true
                }
                #endif
                sharedContentImportModel.updateDestination(sharedContentDestination)
                let initialKey = ComposerDraftStore.Key.from(
                    peerID: selectedPrivatePeerID,
                    fingerprint: selectedPrivatePeerID.flatMap { uiModel?.getFingerprint(for: $0) },
                    channel: locationChannelsModel.selectedChannel
                )
                draftModel.loadInitialDraft(for: initialKey)
                if OnboardingState.shouldPresent() {
                    sheets.showOnboarding = true
                }
                syncNearbyViewingState()
            }
            .onChange(of: colorScheme) { _, newValue in
                appEnvironmentModels.require("ContentView.colorScheme")?.conversationUIModel.setCurrentColorScheme(newValue)
            }
            .onChange(of: appTheme) { _, newValue in
                appEnvironmentModels.require("ContentView.appTheme")?.conversationUIModel.setCurrentTheme(newValue)
            }
            .background(ThemedRootBackground())
            .foregroundColor(palette.primary)
            .focusedSceneValue(\.selectBitchatTab, selectRootTab)
            #if os(macOS)
            .frame(minWidth: 600, minHeight: 400)
            #endif
            .onChange(of: selectedPrivatePeerID) { oldValue, newValue in
                if newValue == nil && !sheets.showSidebar {
                    appChromeModel.clearFingerprint()
                } else if newValue != nil && !isSplitLayout && sheets.isImagePreviewPresented {
                    sheets.isImagePreviewPresented = false
                }
                syncNearbyViewingState()
                sharedContentImportModel.updateDestination(sharedContentDestination)
                let models = appEnvironmentModels.require("ContentView.selectedPrivatePeerID")
                models?.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
                draftModel.switchPrivateDraft(
                    from: oldValue, to: newValue,
                    fingerprint: newValue.flatMap { models?.conversationUIModel.getFingerprint(for: $0) },
                    channel: locationChannelsModel.selectedChannel
                )
            }
            .onChange(of: locationChannelsModel.selectedChannel) { _, newChannel in
                publicSearch.close()
                sharedContentImportModel.updateDestination(sharedContentDestination)
                switch newChannel {
                case .mesh:
                    if selectedTab == .places && activePlaceChannel != nil {
                        activePlaceChannel = nil
                        activePlaceTitle = nil
                    }
                case .location(let channel):
                    if activePlaceChannel?.geohash != channel.geohash {
                        activePlaceTitle = nil
                        if !locationChannelsModel.availableChannels.contains(where: { $0.geohash == channel.geohash }) {
                            locationChannelsModel.resolveBookmarkNameIfNeeded(for: channel.geohash)
                        }
                    }
                    activePlaceChannel = channel
                    if selectedTab != .places {
                        selectedTab = .places
                    }
                }
                // Private drafts are keyed by peer; only public channel switches
                // need a draft swap while no DM is open.
                if selectedPrivatePeerID == nil {
                    appEnvironmentModels?.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
                    draftModel.switchDraft(to: ComposerDraftStore.Key.from(
                        peerID: nil,
                        fingerprint: nil,
                        channel: newChannel
                    ))
                }
            }
            .onChange(of: selectedTab) { _, newTab in
                if isSplitLayout {
                    appChromeModel.clearFingerprint()
                }
                syncNearbyViewingState()
                publicSearch.close()
                if shouldPersistSelection {
                    AppRootTab.persist(newTab)
                }
                switch newTab {
                case .nearby:
                    if case .location = locationChannelsModel.selectedChannel {
                        locationChannelsModel.select(.mesh)
                    }
                case .places:
                    if let place = activePlaceChannel {
                        locationChannelsModel.select(.location(place))
                    }
                case .chats, .settings:
                    break
                }
            }
            .onChange(of: appChromeModel.isAppInfoPresented) { _, presented in
                guard presented else { return }
                if SplitTransitionPolicy.shouldClearPrivateConversationOnTabSwitch(
                    isSplitLayout: isSplitLayout,
                    from: selectedTab,
                    to: .settings,
                    selectedPrivatePeerID: selectedPrivatePeerID
                ) {
                    privateConversationModel.endConversation()
                }
                selectedTab = .settings
                Task { @MainActor in
                    appChromeModel.isAppInfoPresented = false
                }
            }
            .modifier(NotificationRoutingObserversModifier(
                appChromeModel: appChromeModel,
                selectedTab: $selectedTab,
                showWalkieTalkieSheet: $sheets.showWalkieTalkie,
                isImagePreviewPresented: $sheets.isImagePreviewPresented,
                activePlaceChannel: activePlaceChannel,
                activePlaceMode: $activePlaceMode,
                onSyncViewingState: syncNearbyViewingState
            ))
            .onChange(of: scenePhase) { _, phase in
                if phase == .background || phase == .inactive {
                    // Always save, including empty — clearing the composer must
                    // remove the in-memory draft so it does not resurrect on the
                    // next switch back into this conversation.
                    draftModel.saveCurrentDraft()
                }
            }
            .modifier(ContentPresentationModifier(
                sheets: $sheets,
                selectedTab: $selectedTab,
                isSplitLayout: $isSplitLayout,
                windowCountPrivate: $windowCountPrivate,
                isAtBottomPrivate: $isAtBottomPrivate,
                isTextFieldFocused: $isTextFieldFocused,
                draftModel: draftModel,
                voiceRecordingVM: voiceRecordingVM,
                headerHeight: headerHeight,
                sharedContentDestination: sharedContentDestination,
                onSendMessage: sendMessage,
                onConfirmShareImport: applyConfirmedShareImport
            ))
            .onDisappear {
                draftModel.cancelAutocompleteDebounce()
                draftModel.bindIdentityChangeReset(source: nil)
                appEnvironmentModels?.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
                appChromeModel.setPanicPreparation(nil, id: draftModel.id)
                appChromeModel.setLocalMediaWipePreparation(nil, id: draftModel.id)
                appEnvironmentModels?.conversationUIModel.setVoiceCapturePanicHandler(nil, id: draftModel.id)
            }
    }

    private var unreadChatsCount: Int {
        privateInboxModel.unreadPeerIDs.count
    }

    private var rootNavItems: [SectionNavItem<AppRootTab>] {
        [
            SectionNavItem(
                tab: .chats,
                title: String(localized: "tab.chats", defaultValue: "Chats", comment: "Navigation item for Chats inbox"),
                systemImage: "bubble.left.and.bubble.right.fill",
                badgeCount: unreadChatsCount,
                showsAlertDot: unreadChatsCount > 0,
                accessibilityID: "bitchat.nav.tab.chats"
            ),
            SectionNavItem(
                tab: .nearby,
                title: String(localized: "tab.nearby", defaultValue: "Nearby", comment: "Navigation item for Nearby Bluetooth mesh"),
                systemImage: "antenna.radiowaves.left.and.right",
                badgeCount: publicChatModel.unreadMeshMessageCount > 0
                    ? publicChatModel.unreadMeshMessageCount
                    : peerListModel.reachableMeshPeerCount,
                showsAlertDot: publicChatModel.unreadMeshMessageCount > 0,
                accessibilityID: "bitchat.nav.tab.nearby"
            ),
            SectionNavItem(
                tab: .places,
                title: String(localized: "tab.places", defaultValue: "Places", comment: "Navigation item for Places location channels"),
                systemImage: "globe.americas.fill",
                accessibilityID: "bitchat.nav.tab.places"
            ),
            SectionNavItem(
                tab: .settings,
                title: String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Navigation item for Settings"),
                systemImage: "gearshape.fill",
                accessibilityID: "bitchat.nav.tab.settings"
            )
        ]
    }

    private func selectRootTab(_ tab: AppRootTab) {
        let previousTab = selectedTab
        isTextFieldFocused = false
        if SplitTransitionPolicy.shouldClearPrivateConversationOnTabSwitch(
            isSplitLayout: isSplitLayout,
            from: previousTab,
            to: tab,
            selectedPrivatePeerID: selectedPrivatePeerID
        ) {
            privateConversationModel.endConversation()
        }
        if tab == .settings {
            AppInfoView.setSelectedPane(.settings)
        }
        if selectedTab != tab {
            selectedTab = tab
        }
        syncNearbyViewingState()
    }

    private func syncNearbyViewingState() {
        publicChatModel.setViewingNearbyMesh(selectedTab == .nearby && selectedPrivatePeerID == nil)
        let isViewingPlaceChat: Bool = {
            guard selectedTab == .places else { return false }
            if isSplitLayout {
                // In Town Square book mode, Place Chat stays visible on the
                // leading pane alongside Place Feed (or an inline GeoDM).
                return activePlaceChannel != nil
            }
            return selectedPrivatePeerID == nil && activePlaceMode == .chat
        }()
        appChromeModel.visibleGeohashChat = isViewingPlaceChat ? activePlaceChannel?.geohash.lowercased() : nil
    }

    private func handleSplitLayoutChange(to newSplit: Bool) {
        guard isSplitLayout != newSplit else { return }
        isSplitLayout = newSplit
        sheets.showSidebar = SplitTransitionPolicy.showSidebarAfterLayoutChange(
            toSplit: newSplit,
            selectedPrivatePeerID: selectedPrivatePeerID
        )
        if newSplit && sheets.showWalkieTalkie {
            sheets.showWalkieTalkie = false
            if selectedTab == .nearby {
                nearbyCockpitMode = .walkieTalkie
            }
        } else if !newSplit && sheets.isImagePreviewPresented && (sheets.showSidebar || selectedPrivatePeerID != nil) {
            sheets.isImagePreviewPresented = false
        }
        syncNearbyViewingState()
    }

    private func togglePublicSearch() {
        withAnimation(.easeInOut(duration: 0.18)) {
            if publicSearch.isPresented {
                publicSearch.close()
            } else {
                publicSearch.open()
            }
        }
    }

    private func openPeople(inSplit: Bool) {
        if !inSplit {
            withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                sheets.showSidebar.toggle()
            }
        } else if selectedTab == .nearby {
            if selectedPrivatePeerID != nil {
                privateConversationModel.endConversation()
            }
            nearbyCockpitMode = .peers
        } else if selectedTab == .places {
            sheets.showPlacePeople = true
        }
    }

    private func openWalkieTalkie(inSplit: Bool) {
        isTextFieldFocused = false
        if inSplit && selectedTab == .nearby && selectedPrivatePeerID == nil {
            nearbyCockpitMode = .walkieTalkie
        } else {
            sheets.showWalkieTalkie = true
        }
    }

    #if os(iOS)
    @ViewBuilder
    private func withVerticalRailEdge<Content: View>(
        @ViewBuilder content: @escaping (VerticalRailEdge?) -> Content
    ) -> some View {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            SystemVerticalBarEdgeReader(content: content)
        } else {
            content(nil)
        }
        #else
        content(nil)
        #endif
    }
    #endif

    @ViewBuilder
    private var adaptiveRootContainer: some View {
        #if os(iOS)
        withVerticalRailEdge { verticalRailEdge in
            ZStack {
                GeometryReader { proxy in
                    let isRTL = layoutDirection == .rightToLeft
                    let splitLayout = ContentSplitLayout.resolve(
                        isRegularWidth: horizontalSizeClass == .regular,
                        width: proxy.size.width,
                        height: proxy.size.height,
                        leadingInset: proxy.safeAreaInsets.leading,
                        trailingInset: proxy.safeAreaInsets.trailing,
                        isRightToLeft: isRTL,
                        isPad: UIDevice.current.userInterfaceIdiom == .pad,
                        division: ContentSplitLayout.division(in: proxy)
                    )
                    let flexLayout: ContentFlexLayout? = splitLayout == nil
                        ? ContentFlexLayout.resolve(
                            height: proxy.size.height,
                            division: ContentFlexLayout.activeDivision(in: proxy)
                        )
                        : nil
                    let cornerClearance = TopCornerClearance.from(proxy: proxy, isRightToLeft: isRTL)
                    let resolvedRailLayout = DuoVerticalRailLayout.resolve(
                        preferredEdge: verticalRailEdge,
                        safeArea: proxy.safeAreaInsets,
                        containerWidth: proxy.size.width,
                        isRightToLeft: isRTL,
                        occlusions: DuoVerticalRailLayout.occlusions(in: proxy),
                        statusCornerHeight: verticalRailEdge.map {
                            DuoVerticalRailLayout.statusCornerHeight(in: proxy, edge: $0, isRightToLeft: isRTL)
                        } ?? 0
                    )
                    let effectiveRailLayout = resolvedRailLayout ?? verticalRailLayoutOverride
                    let usesVerticalRail = effectiveRailLayout != nil || inheritedUsesVerticalChromeRail

                    tabRootView(
                        splitLayout: splitLayout,
                        cornerClearance: cornerClearance
                    )
                    .environment(\.isSplitLayout, splitLayout != nil)
                    .environment(\.usesWideNavStrip, splitLayout != nil && !usesVerticalRail)
                    .environment(\.usesVerticalChromeRail, usesVerticalRail)
                    .environment(\.contentFlexLayout, flexLayout)
                    .environment(\.topCornerClearance, cornerClearance)
                    .preference(key: VerticalRailLayoutPreferenceKey.self, value: effectiveRailLayout)
                    .onAppear {
                        handleSplitLayoutChange(to: splitLayout != nil)
                    }
                    .onChange(of: splitLayout != nil) { _, newSplit in
                        handleSplitLayoutChange(to: newSplit)
                    }
                }

                if let rail = activeVerticalRailLayout ?? verticalRailLayoutOverride {
                    ContentNavigationRail(
                        layout: rail,
                        selectedTab: selectedTab,
                        navItems: rootNavItems,
                        isSplitLayout: isSplitLayout,
                        isPrivateChatOpen: selectedPrivatePeerID != nil,
                        nearbyCockpitMode: nearbyCockpitMode,
                        activePlaceChannel: activePlaceChannel,
                        activePlaceMode: activePlaceMode,
                        placesTabMode: $placesTabMode,
                        placeShareRequestToken: $placeShareRequestToken,
                        sheets: $sheets,
                        search: publicSearch,
                        onSelectTab: selectRootTab,
                        onOpenPeople: { openPeople(inSplit: isSplitLayout) },
                        onOpenWalkieTalkie: { openWalkieTalkie(inSplit: isSplitLayout) },
                        onToggleSearch: togglePublicSearch
                    )
                }
            }
            .onPreferenceChange(VerticalRailLayoutPreferenceKey.self) { newRail in
                if activeVerticalRailLayout != newRail {
                    activeVerticalRailLayout = newRail
                }
            }
        }
        #else
        GeometryReader { proxy in
            let splitLayout = ContentSplitLayout.resolveDesktop(
                width: proxy.size.width,
                height: proxy.size.height
            )
            tabRootView(
                splitLayout: splitLayout,
                cornerClearance: .zero
            )
            .environment(\.isSplitLayout, splitLayout != nil)
            .environment(\.usesWideNavStrip, splitLayout != nil)
            .environment(\.usesVerticalChromeRail, false)
            .environment(\.contentFlexLayout, nil)
            .environment(\.topCornerClearance, .zero)
            .onAppear {
                handleSplitLayoutChange(to: splitLayout != nil)
            }
            .onChange(of: splitLayout != nil) { _, newSplit in
                handleSplitLayoutChange(to: newSplit)
            }
        }
        #endif
    }

    private func inlinePrivateDetailPane() -> some View {
        InlinePrivateDetailPane(
            showSidebar: $sheets.showSidebar,
            draftModel: draftModel,
            windowCountPrivate: $windowCountPrivate,
            isAtBottomPrivate: $isAtBottomPrivate,
            isTextFieldFocused: $isTextFieldFocused,
            voiceRecordingVM: voiceRecordingVM,
            showWalkieTalkieSheet: $sheets.showWalkieTalkie,
            headerHeight: headerHeight,
            onSendMessage: sendMessage,
            mediaPickerMode: $sheets.mediaPickerMode
        )
    }

    private func tabRootView(
        splitLayout: ContentSplitLayout?,
        cornerClearance: TopCornerClearance
    ) -> some View {
        Group {
            switch selectedTab {
            case .chats:
                let inbox = ChatsInboxView(
                    navItems: rootNavItems,
                    onSelectTab: selectRootTab,
                    onOpenAddFriend: { sheets.showAddFriend = true },
                    onOpenCreateGroup: { sheets.showCreateGroup = true },
                    onSwitchToNearby: { selectRootTab(.nearby) },
                    onSwitchToPlaces: {
                        activePlaceChannel = nil
                        activePlaceTitle = nil
                        selectRootTab(.places)
                    }
                )
                if let layout = splitLayout {
                    HStack(spacing: 0) {
                        inbox
                            .frame(width: layout.leadingWidth)
                            .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

                        ContentColumnGap(width: layout.gapWidth)

                        Group {
                            if selectedPrivatePeerID != nil {
                                inlinePrivateDetailPane()
                            } else {
                                SplitEmptyDetailView(
                                    onOpenAddFriend: { sheets.showAddFriend = true },
                                    onOpenCreateGroup: { sheets.showCreateGroup = true }
                                )
                            }
                        }
                        .frame(width: layout.trailingWidth)
                        .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
                    }
                } else {
                    inbox
                }

            case .nearby:
                if let layout = splitLayout {
                    HStack(spacing: 0) {
                        publicConversation(inSplit: true)
                        .frame(width: layout.leadingWidth)
                        .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

                        ContentColumnGap(width: layout.gapWidth)

                        Group {
                            if selectedPrivatePeerID != nil {
                                inlinePrivateDetailPane()
                            } else {
                                NearbyCockpitPane(
                                    mode: $nearbyCockpitMode,
                                    showSidebar: $sheets.showSidebar,
                                    showVerifySheet: $sheets.showCockpitVerification,
                                    voiceRecordingVM: voiceRecordingVM
                                )
                            }
                        }
                        .frame(width: layout.trailingWidth)
                        .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
                    }
                } else {
                    publicConversation(inSplit: false)
                }

            case .places:
                PlacesTabView(
                    navItems: rootNavItems,
                    onSelectTab: selectRootTab,
                    activeLocationChannel: $activePlaceChannel,
                    activeLocationTitle: $activePlaceTitle,
                    splitLayout: splitLayout,
                    externalTabMode: $placesTabMode,
                    externalShowPublicProfileSheet: $sheets.showPlacesProfile,
                    externalShowGlobePicker: $sheets.showPlacesGlobePicker
                ) { channel in
                    let placeName = locationChannelsModel.displayTitle(
                        for: channel,
                        explicitTitle: activePlaceTitle
                    )
                    publicConversation(
                        onBack: {
                            activePlaceMode = .chat
                            activePlaceChannel = nil
                            activePlaceTitle = nil
                        },
                        placeTitle: placeName,
                        placeChannel: channel,
                        inSplit: splitLayout != nil
                    )
                } townSquareTrailing: { channel in
                    if selectedPrivatePeerID != nil {
                        inlinePrivateDetailPane()
                    } else {
                        PlaceFeedTrailingPane(
                            channel: channel,
                            onOpenPeople: { sheets.showPlacePeople = true }
                        )
                    }
                }
                .onChange(of: activePlaceChannel) { oldPlace, newPlace in
                    activePlaceMode = .chat
                    if SplitTransitionPolicy.shouldCloseGeoDMOnPlaceChange(
                        oldGeohash: oldPlace?.geohash,
                        newGeohash: newPlace?.geohash,
                        selectedPrivatePeerID: selectedPrivatePeerID
                    ) {
                        privateConversationModel.endConversation()
                    }
                }

            case .settings:
                AppInfoView(
                    services: appEnvironmentModels?.viewServices,
                    topologyProvider: { appChromeModel.meshTopologyDisplayModel() },
                    onPanicWipe: { appChromeModel.panicClearAllData() },
                    onClearPersistedHistory: { appChromeModel.clearPersistedPrivateHistory() },
                    nicknameBinding: Binding(
                        get: { appChromeModel.nickname },
                        set: { appChromeModel.setNickname($0) }
                    ),
                    onCommitNickname: { appChromeModel.validateAndSaveNickname() },
                    isEmbeddedInTab: true,
                    navItems: rootNavItems,
                    onSelectTab: selectRootTab,
                    onTripleTapPanic: { appChromeModel.requestPanicWipe() },
                    splitLayout: splitLayout
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bitchat.root.container")
    }

    private func publicConversation(
        onBack: (() -> Void)? = nil,
        placeTitle: String? = nil,
        placeChannel: GeohashChannel? = nil,
        inSplit: Bool
    ) -> some View {
        // A book layout keeps chat in the leading pane while its feed has
        // a separate pane. Compact rooms switch between the two surfaces.
        let mode = placeChannel != nil && !inSplit ? $activePlaceMode : nil
        let baseHeader = ContentHeaderView(
            showSidebar: $sheets.showSidebar,
            navItems: rootNavItems,
            onSelectTab: selectRootTab,
            onBack: onBack,
            placeTitle: placeTitle,
            placeMode: mode,
            isSearchActive: publicSearch.isPresented,
            onToggleSearch: togglePublicSearch,
            onOpenWalkieTalkie: { openWalkieTalkie(inSplit: inSplit) },
            onPeopleTap: inSplit ? { openPeople(inSplit: true) } : nil
        )
        #if os(iOS)
        let header = baseHeader.shareRequestToken(placeShareRequestToken)
        #else
        let header = baseHeader
        #endif

        return PublicConversationPane(
            header: header,
            composer: ContentComposerView(
                draftModel: draftModel,
                isTextFieldFocused: $isTextFieldFocused,
                voiceRecordingVM: voiceRecordingVM,
                onSendMessage: sendMessage,
                mediaPickerMode: $sheets.mediaPickerMode
            ),
            placeChannel: placeChannel,
            isShowingPlaceFeed: mode?.wrappedValue == .feed,
            search: publicSearch,
            viewport: $publicViewport,
            showSidebar: $sheets.showSidebar,
            isTextFieldFocused: $isTextFieldFocused,
            onCloseSearch: togglePublicSearch
        )
    }

    private func sendMessage() {
        guard let models = appEnvironmentModels.require("ContentView.sendMessage") else { return }
        // Resolve the destination and accept the draft in the same main-actor
        // turn as the tap, before any pending navigation changes the selection.
        guard draftModel.takeMessageToSend(ifAcceptedBy: models.conversationUIModel.sendMessage) != nil else { return }
        models.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
    }

    enum SystemPTTOwner: Hashable, Sendable {
        case channel
    }

    #if os(iOS)
    @MainActor
    static func bindSystemPTTCallbacks(
        on manager: SystemPTTChannelManager = .shared,
        voiceRecordingVM: VoiceRecordingViewModel,
        uiModel: ConversationUIModel?
    ) {
        manager.onSystemTransmitBegan = { [weak voiceRecordingVM] target in
            guard let voiceRecordingVM else { return }
            Self.handleSystemPTTTransmitBegan(
                target: target,
                voiceRecordingVM: voiceRecordingVM
            )
        }
        manager.onSystemTransmitEnded = { [weak voiceRecordingVM, weak uiModel] in
            guard let voiceRecordingVM, let uiModel else { return }
            Self.handleSystemPTTTransmitEnded(
                voiceRecordingVM: voiceRecordingVM,
                completion: uiModel.sendVoiceNote(at:target:)
            )
        }
        manager.onSystemTransmitCanceled = { [weak voiceRecordingVM] in
            voiceRecordingVM?.panicWipe()
        }
    }
    #endif

    @MainActor
    static func handleSystemPTTTransmitBegan(
        target: VoiceNoteTarget?,
        voiceRecordingVM: VoiceRecordingViewModel
    ) {
        // Fail closed when no explicit Lock-Screen PTT target is bound so an
        // unpinned/restored callback can never fall back to the open UI chat.
        guard let target else { return }
        if case .error = voiceRecordingVM.state {
            voiceRecordingVM.showAlert = false
        }
        voiceRecordingVM.start(
            shouldShow: true,
            target: target,
            owner: SystemPTTOwner.channel
        )
    }

    @MainActor
    static func handleSystemPTTTransmitEnded(
        voiceRecordingVM: VoiceRecordingViewModel,
        completion: ((URL, VoiceNoteTarget?) -> Void)?
    ) {
        voiceRecordingVM.finish(
            owner: SystemPTTOwner.channel,
            completion: completion
        )
    }

    @MainActor
    static func prepareForPanic(
        voiceRecordingVM: VoiceRecordingViewModel?,
        draftModel: ComposerDraftModel?,
        leaveSystemPTTChannel: () -> Void = { SystemPTTChannelManager.shared.leaveCurrentChannel(abortActiveCapture: true) },
        clearImagePreview: () -> Void = {},
        clearRootModals: () -> Void = {}
    ) {
        // Abort active/finalizing PTT capture synchronously before
        // leaveCurrentChannel() can invoke onSystemTransmitEnded -> finish().
        voiceRecordingVM?.panicWipe()
        leaveSystemPTTChannel()
        clearImagePreview()
        clearRootModals()
        // Drop in-memory composer text before ChatViewModel resets
        // persisted drafts — otherwise the next inactive/background
        // transition would write the pre-wipe draft back.
        draftModel?.resetForPanic()
    }

    @MainActor
    static func prepareForLocalMediaWipe(
        voiceRecordingVM: VoiceRecordingViewModel?
    ) {
        // Cancel active, suspended-acquire, or finalizing outgoing voice
        // capture synchronously before local media deletion proceeds, without
        // wiping composer drafts or leaving Everyday Mode System PTT channels.
        voiceRecordingVM?.panicWipe()
    }
}

#if os(iOS)
private struct VerticalRailLayoutPreferenceKey: PreferenceKey {
    static let defaultValue: DuoVerticalRailLayout? = nil

    static func reduce(value: inout DuoVerticalRailLayout?, nextValue: () -> DuoVerticalRailLayout?) {
        value = nextValue() ?? value
    }
}

private struct VerticalRailLayoutOverrideEnvironmentKey: EnvironmentKey {
    static let defaultValue: DuoVerticalRailLayout? = nil
}

extension EnvironmentValues {
    /// Allows simulator smoke tests and previews to inject a resolved Duo
    /// vertical rail layout when `toolbarVerticalEdge` is unavailable.
    var verticalRailLayoutOverride: DuoVerticalRailLayout? {
        get { self[VerticalRailLayoutOverrideEnvironmentKey.self] }
        set { self[VerticalRailLayoutOverrideEnvironmentKey.self] = newValue }
    }
}
#endif

#if os(iOS) && canImport(SwiftUI, _version: 8.0.85)
@available(iOS 27.1, *)
private struct SystemVerticalBarEdgeReader<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    @ViewBuilder let content: (VerticalRailEdge?) -> Content

    var body: some View {
        let edge: VerticalRailEdge? = switch toolbarVerticalEdge {
        case .leading: .leading
        case .trailing: .trailing
        case nil: nil
        }
        content(edge)
    }
}
#endif
