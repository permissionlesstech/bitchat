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

struct ContentRootModalPresentationState {
    var isPeopleSheetPresented = false
    var isAppInfoPresented = false
    var isFingerprintPresented = false
    var isNoticesSheetPresented = false
    var isImagePreviewPresented = false
    var isVoiceAlertPresented = false
    var isScreenshotPrivacyAlertPresented = false
    var isMediaPickerPresented = false
    var isOnboardingPresented = false
    var isWalkieTalkiePresented = false
    var isLegacyConsentPresented = false

    var hasPresentation: Bool {
        isPeopleSheetPresented
            || isAppInfoPresented
            || isFingerprintPresented
            || isNoticesSheetPresented
            || isImagePreviewPresented
            || isVoiceAlertPresented
            || isScreenshotPrivacyAlertPresented
            || isMediaPickerPresented
            || isOnboardingPresented
            || isWalkieTalkiePresented
            || isLegacyConsentPresented
    }
}

extension ContentRootModalPresentationState {
    @MainActor
    init(
        appChromeModel: AppChromeModel,
        isPeopleSheetPresented: Bool = false,
        isImagePreviewPresented: Bool = false,
        isVoiceAlertPresented: Bool = false,
        isMediaPickerPresented: Bool = false,
        isOnboardingPresented: Bool = false,
        isWalkieTalkiePresented: Bool = false,
        isLegacyConsentPresented: Bool = false
    ) {
        self.init(
            isPeopleSheetPresented: isPeopleSheetPresented,
            isAppInfoPresented: appChromeModel.isAppInfoPresented,
            isFingerprintPresented:
                appChromeModel.showingFingerprintFor != nil,
            isNoticesSheetPresented:
                appChromeModel.isNoticesSheetPresented,
            isImagePreviewPresented: isImagePreviewPresented,
            isVoiceAlertPresented: isVoiceAlertPresented,
            isScreenshotPrivacyAlertPresented:
                appChromeModel.showScreenshotPrivacyWarning,
            isMediaPickerPresented: isMediaPickerPresented,
            isOnboardingPresented: isOnboardingPresented,
            isWalkieTalkiePresented: isWalkieTalkiePresented,
            isLegacyConsentPresented: isLegacyConsentPresented
        )
    }
}

enum MediaPickerMode: Equatable {
    case photoLibrary
    #if os(iOS)
    case camera
    #endif
}

extension View {
    func mediaPickerPresentation(
        mode: Binding<MediaPickerMode?>,
        isActive: Bool,
        conversationUIModel: ConversationUIModel?,
        destination: MediaDestination? = nil
    ) -> some View {
        let isPresented = Binding<Bool>(
            get: { mode.wrappedValue != nil && isActive },
            set: { newValue in
                if !newValue {
                    mode.wrappedValue = nil
                }
            }
        )
        #if os(iOS)
        let requestedSourceType: UIImagePickerController.SourceType =
            mode.wrappedValue == .camera ? .camera : .photoLibrary
        let sourceType = ImagePickerView.resolvedSourceType(for: requestedSourceType)
        return fullScreenCover(isPresented: isPresented) {
            let boundDestination = destination
            ImagePickerView(sourceType: sourceType) { image in
                mode.wrappedValue = nil
                conversationUIModel?.processSelectedImage(image, destination: boundDestination)
            }
            .ignoresSafeArea()
        }
        #else
        return sheet(isPresented: isPresented) {
            let boundDestination = destination
            MacImagePickerView { url in
                mode.wrappedValue = nil
                conversationUIModel?.processSelectedImage(from: url, destination: boundDestination)
            }
        }
        #endif
    }

    func voiceAndBluetoothAlerts(
        voiceRecordingVM: VoiceRecordingViewModel,
        appChromeModel: AppChromeModel,
        isVoiceAlertPresented: Binding<Bool>,
        isBluetoothAlertPresented: Binding<Bool>
    ) -> some View {
        self
            .alert(
                Text(String(localized: "voice.error.title", defaultValue: "recording error", comment: "Title of the voice recording error alert")),
                isPresented: isVoiceAlertPresented,
                actions: {
                    Button(String(localized: "common.ok"), role: .cancel) {}
                    if voiceRecordingVM.state == .permissionDenied {
                        Button(String(localized: "location_channels.action.open_settings")) {
                            SystemSettings.microphone.open()
                        }
                    }
                },
                message: {
                    Text(voiceRecordingVM.state.alertMessage)
                }
            )
            .alert(String(localized: "content.alert.bluetooth_required.title"), isPresented: isBluetoothAlertPresented) {
                Button(String(localized: "content.alert.bluetooth_required.settings")) {
                    // Powered-off needs the radio controls, not the privacy pane.
                    (appChromeModel.bluetoothState == .poweredOff
                        ? SystemSettings.bluetoothPower
                        : SystemSettings.bluetooth).open()
                }
                Button(String(localized: "common.ok"), role: .cancel) {}
            } message: {
                Text(appChromeModel.bluetoothAlertMessage)
            }
    }
}

/// On macOS, disables the default system focus ring on TextFields.
/// On iOS this is a no-op.
struct FocusEffectDisabledModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.focusEffectDisabled()
        #else
        content
        #endif
    }
}

/// Extracted from `ContentView.body` to keep SwiftUI modifier chains shallow
/// for fast type-checking across Xcode toolchains.
private struct NotificationRoutingObserversModifier: ViewModifier {
    let appChromeModel: AppChromeModel
    @Binding var selectedTab: AppRootTab
    @Binding var showWalkieTalkieSheet: Bool
    let activePlaceChannel: GeohashChannel?
    let activePlaceMode: PlaceRoomMode
    let onSyncViewingState: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: appChromeModel.requestedRootTab) { _, _ in
                guard let target = appChromeModel.consumeRequestedRootTab() else { return }
                selectedTab = target
            }
            .onChange(of: appChromeModel.dismissWalkieTalkieToken) { _, _ in
                if showWalkieTalkieSheet {
                    showWalkieTalkieSheet = false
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

enum AppRootTab: String, Hashable {
    case chats
    case nearby
    case places
    case settings

    static let storageKey = "app.lastSelectedTab"

    static func persisted(in defaults: UserDefaults = .standard) -> AppRootTab {
        guard let raw = defaults.string(forKey: storageKey),
              let tab = AppRootTab(rawValue: raw) else {
            return .chats
        }
        return tab
    }

    static func persist(_ tab: AppRootTab, in defaults: UserDefaults = .standard) {
        defaults.set(tab.rawValue, forKey: storageKey)
    }
}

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
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.appTheme) private var appTheme
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var selectedTab: AppRootTab
    @State private var activePlaceChannel: GeohashChannel? = nil
    @State private var activePlaceTitle: String? = nil
    @State private var activePlaceMode: PlaceRoomMode = .chat
    @State private var isSplitLayout = false
    @State private var nearbyCockpitMode: NearbyCockpitMode = .peers
    @State private var showCockpitVerifySheet = false
    @State private var showPlacePeopleSheet = false
    @State private var showAddFriendSheet = false
    @State private var showCreateGroupSheet = false
    @State private var showOnboardingSheet = false
    @State private var showWalkieTalkieSheet = false
    @State private var showSidebar = false
    @State private var pendingRootOpenConversationPeerID: PeerID?
    @State private var pendingRootImagePreviewURL: URL?
    @State private var isAtBottomPublic = true
    @State private var isAtBottomPrivate = true
    @State private var imagePreviewURL: URL?
    @State private var mediaPickerMode: MediaPickerMode?
    @ScaledMetric(relativeTo: .body) private var headerHeight: CGFloat = 44
    @State private var windowCountPublic: Int = TransportConfig.uiWindowInitialCountPublic
    @State private var windowCountPrivate: [PeerID: Int] = [:]
    @State private var topChromeHeight: CGFloat = ChromeMetrics.barHeight + 4
    @State private var bottomChromeHeight: CGFloat = 54
    @State private var isPublicSearchPresented = false
    @State private var publicSearchQuery = ""
    @State private var publicSearchMatches: [String] = []
    @State private var publicSearchMatchIndex: Int? = nil
    @State private var publicSearchJumpNonce = 0
    @State private var publicSearchTask: Task<Void, Never>?

    private let shouldPersistSelection: Bool

    init(initialTab: AppRootTab? = nil) {
        self.shouldPersistSelection = (initialTab == nil)
        _selectedTab = State(initialValue: initialTab ?? AppRootTab.persisted())
    }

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

    private var usesGlassLayout: Bool { appTheme.usesGlassChrome }

    private var isPeopleSheetPresented: Bool {
        PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
            isSplitLayout: isSplitLayout,
            showWalkieTalkieSheet: showWalkieTalkieSheet,
            showSidebar: showSidebar,
            selectedPrivatePeerID: selectedPrivatePeerID
        )
    }

    private var currentMediaDestination: MediaDestination {
        MediaDestination.from(
            selectedPeerID: selectedPrivatePeerID,
            activeChannel: locationChannelsModel.selectedChannel
        )
    }

    private func rootModalPresentationState(
        includingVoiceAlert: Bool
    ) -> ContentRootModalPresentationState {
        ContentRootModalPresentationState(
            appChromeModel: appChromeModel,
            isPeopleSheetPresented: isPeopleSheetPresented,
            isImagePreviewPresented: imagePreviewURL != nil,
            isVoiceAlertPresented: includingVoiceAlert && voiceRecordingVM.showAlert,
            isMediaPickerPresented: mediaPickerMode != nil,
            isOnboardingPresented: showOnboardingSheet,
            isWalkieTalkiePresented: showWalkieTalkieSheet,
            isLegacyConsentPresented: !isPeopleSheetPresented
                && appEnvironmentModels?.conversationUIModel.legacyPrivateMediaConsentRequest != nil
        )
    }

    private var hasRootModalPresentation: Bool {
        rootModalPresentationState(includingVoiceAlert: true).hasPresentation
    }

    /// The voice alert cannot defer to itself: its own binding must keep
    /// reporting `true` while it is the presented modal.
    private var hasRootModalPresentationBesidesVoiceAlert: Bool {
        rootModalPresentationState(includingVoiceAlert: false).hasPresentation
    }

    private var rootBluetoothAlertBinding: Binding<Bool> {
        Binding(
            get: {
                scenePhase == .active
                    && appChromeModel.showBluetoothAlert
                    && !hasRootModalPresentation
            },
            set: { isPresented in
                guard !isPresented,
                      scenePhase == .active,
                      !hasRootModalPresentation else {
                    return
                }
                // SwiftUI can invoke this setter inside a view update (the
                // alert dismisses when a scenePhase change re-evaluates the
                // `get`); publishing synchronously there is undefined
                // behavior, so defer the write one hop.
                Task { @MainActor in
                    appChromeModel.dismissBluetoothAlert()
                }
            }
        )
    }

    /// Voice recording errors can surface while the people/DM sheet is up
    /// (recording happens inside the sheet). Presenting the root alert then
    /// would force-dismiss the sheet, so the root copy defers to any other
    /// root modal; the sheet presents its own copy. Mirrors the Bluetooth
    /// alert treatment above.
    private var rootVoiceAlertBinding: Binding<Bool> {
        Binding(
            get: {
                scenePhase == .active
                    && voiceRecordingVM.showAlert
                    && !hasRootModalPresentationBesidesVoiceAlert
            },
            set: { isPresented in
                guard !isPresented,
                      scenePhase == .active,
                      !hasRootModalPresentationBesidesVoiceAlert else {
                    return
                }
                // Same deferral as the Bluetooth alert above: the setter can
                // run inside a view update when the sheet state changes.
                Task { @MainActor in
                    voiceRecordingVM.showAlert = false
                }
            }
        )
    }

    var body: some View {
        @Bindable var chrome = appChromeModel
        adaptiveRootContainer
            .environment(\.composerDraftModel, draftModel)
            .onAppear { [appEnvironmentModels, voiceRecordingVM, draftModel] in
                let uiModel = appEnvironmentModels.require("ContentView.onAppear")?.conversationUIModel
                uiModel?.setCurrentColorScheme(colorScheme)
                uiModel?.setCurrentTheme(appTheme)
                voiceRecordingVM.sessionProvider = { [weak uiModel] in
                    uiModel?.makeVoiceCaptureSession() ?? VoiceNoteCaptureSession()
                }
                #if os(iOS)
                appChromeModel.setSplitLayoutScreenshotProbe {
                    isSplitLayout ? (selectedTab == .places) : nil
                }
                SystemPTTChannelManager.shared.warmUpIfNeeded()
                SystemPTTChannelManager.shared.onSystemTransmitBegan = { [weak voiceRecordingVM, weak uiModel] target in
                    guard let voiceRecordingVM, let uiModel else { return }
                    if case .error = voiceRecordingVM.state {
                        voiceRecordingVM.showAlert = false
                    }
                    voiceRecordingVM.start(
                        shouldShow: target != nil || uiModel.canSendVoiceInCurrentContext,
                        target: target
                    )
                }
                SystemPTTChannelManager.shared.onSystemTransmitEnded = { [weak voiceRecordingVM, weak uiModel] in
                    guard let voiceRecordingVM, let uiModel else { return }
                    voiceRecordingVM.finish(completion: uiModel.sendVoiceNote(at:target:))
                }
                #endif
                appChromeModel.setPanicPreparation({ [weak voiceRecordingVM, weak draftModel] in
                    SystemPTTChannelManager.shared.leaveCurrentChannel()
                    voiceRecordingVM?.panicWipe()
                    // Drop in-memory composer text before ChatViewModel resets
                    // persisted drafts — otherwise the next inactive/background
                    // transition would write the pre-wipe draft back.
                    draftModel?.resetForPanic()
                }, id: draftModel.id)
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
                    showOnboardingSheet = true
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
        #if os(macOS)
        .frame(minWidth: 600, minHeight: 400)
        #endif
        .onChange(of: selectedPrivatePeerID) { _, newValue in
            if newValue == nil && !showSidebar {
                appChromeModel.clearFingerprint()
            }
            syncNearbyViewingState()
            sharedContentImportModel.updateDestination(sharedContentDestination)
            let models = appEnvironmentModels.require("ContentView.selectedPrivatePeerID")
            models?.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
            draftModel.switchDraft(to: ComposerDraftStore.Key.from(
                peerID: newValue,
                fingerprint: newValue.flatMap { models?.conversationUIModel.getFingerprint(for: $0) },
                channel: locationChannelsModel.selectedChannel
            ))
        }
        .onChange(of: locationChannelsModel.selectedChannel) { _, newChannel in
            isPublicSearchPresented = false
            publicSearchTask?.cancel()
            publicSearchQuery = ""
            publicSearchMatches = []
            publicSearchMatchIndex = nil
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
            isPublicSearchPresented = false
            publicSearchTask?.cancel()
            publicSearchQuery = ""
            publicSearchMatches = []
            publicSearchMatchIndex = nil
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
            selectedTab = .settings
            Task { @MainActor in
                appChromeModel.isAppInfoPresented = false
            }
        }
        .modifier(NotificationRoutingObserversModifier(
            appChromeModel: appChromeModel,
            selectedTab: $selectedTab,
            showWalkieTalkieSheet: $showWalkieTalkieSheet,
            activePlaceChannel: activePlaceChannel,
            activePlaceMode: activePlaceMode,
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
        .sheet(
            isPresented: Binding(
                get: { isPeopleSheetPresented },
                set: { isPresented in
                    if !isPresented {
                        showSidebar = false
                        if PeopleSheetPresentationPolicy.shouldClearContactDetailOnPeopleSheetDismiss(
                            scenePhase: scenePhase,
                            isBluetoothAlertPresented: appChromeModel.showBluetoothAlert,
                            isVoiceAlertPresented: voiceRecordingVM.showAlert,
                            isSplitLayout: isSplitLayout,
                            selectedPrivatePeerID: selectedPrivatePeerID
                        ) {
                            appChromeModel.clearFingerprint()
                        }
                        // Layout-driven dismissal (unfolding into book split)
                        // and scene/alert reconciliation are not user requests
                        // to leave the conversation.
                        if PeopleSheetPresentationPolicy.shouldEndConversationOnSheetDismiss(
                            scenePhase: scenePhase,
                            isBluetoothAlertPresented: appChromeModel.showBluetoothAlert,
                            isVoiceAlertPresented: voiceRecordingVM.showAlert,
                            isSplitLayout: isSplitLayout
                        ) {
                            privateConversationModel.endConversation()
                        }
                    }
                }
            )
        ) {
            if let models = appEnvironmentModels.require("ContentView.peopleSheet") {
                ContentPeopleSheetView(
                    showSidebar: $showSidebar,
                    draftModel: draftModel,
                    imagePreviewURL: $imagePreviewURL,
                    windowCountPrivate: $windowCountPrivate,
                    isAtBottomPrivate: $isAtBottomPrivate,
                    isTextFieldFocused: $isTextFieldFocused,
                    voiceRecordingVM: voiceRecordingVM,
                    headerHeight: headerHeight,
                    onSendMessage: sendMessage,
                    mediaPickerMode: $mediaPickerMode
                )
                // Sheets + NavigationStack can drop inherited EnvironmentObjects on
                // some iOS versions (#1558). Re-inject every model the sheet tree
                // reads so ContentPeopleListView / PrivateMessageListView never crash.
                .installAppEnvironment(models)
            }
        }
        .sheet(isPresented: $showAddFriendSheet) {
            AddFriendSheet { _ in
                selectedTab = .chats
            }
            .environment(appChromeModel)
        }
        .sheet(isPresented: $showOnboardingSheet, onDismiss: {
            OnboardingState.markCompleted()
            NotificationService.shared.requestAuthorization()
        }) {
            OnboardingSheetView { openAddFriend in
                if openAddFriend {
                    Task { @MainActor in
                        showAddFriendSheet = true
                    }
                }
            }
            .environment(appChromeModel)
            .environment(locationChannelsModel)
        }
        .sheet(isPresented: $showCreateGroupSheet) {
            CreateGroupSheet(
                onRequestAddFriend: { showAddFriendSheet = true },
                onGroupCreated: { selectedTab = .chats }
            )
            .environment(peerListModel)
        }
        .sheet(isPresented: $showWalkieTalkieSheet) {
            if let models = appEnvironmentModels.require("ContentView.walkieTalkieSheet") {
                WalkieTalkieSheetView(voiceRecordingVM: voiceRecordingVM)
                    .installAppEnvironment(models)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    #endif
            }
        }
        .sheet(
            isPresented: Binding(
                get: {
                    PeopleSheetPresentationPolicy.shouldPresentRootContactDetailSheet(
                        showingContactFor: appChromeModel.showingFingerprintFor,
                        isPeopleSheetPresented: isPeopleSheetPresented,
                        showWalkieTalkieSheet: showWalkieTalkieSheet
                    )
                },
                set: { isPresented in
                    if !isPresented {
                        appChromeModel.clearFingerprint()
                    }
                }
            ),
            onDismiss: {
                if let peerToOpen = pendingRootOpenConversationPeerID {
                    pendingRootOpenConversationPeerID = nil
                    privateConversationModel.openConversation(for: peerToOpen)
                    if !isSplitLayout {
                        showSidebar = true
                    }
                } else if let previewURL = pendingRootImagePreviewURL {
                    pendingRootImagePreviewURL = nil
                    imagePreviewURL = previewURL
                }
            }
        ) {
            if let peerID = appChromeModel.showingFingerprintFor,
               let models = appEnvironmentModels.require("ContentView.contactDetailSheet") {
                let activeDM = selectedPrivatePeerID
                let isInDirectChat = activeDM != nil && activeDM?.isGroup == false
                ContactDetailSheet(
                    peerID: peerID,
                    conversationPeerID: isInDirectChat ? activeDM : nil,
                    isInDirectChat: isInDirectChat,
                    actions: ContactDetailActions(
                        onDirectMessage: isInDirectChat ? nil : {
                            pendingRootOpenConversationPeerID = peerID
                        },
                        onOpenConversation: { targetPeerID in
                            pendingRootOpenConversationPeerID = targetPeerID
                        },
                        onOpenImagePreview: { url in
                            pendingRootImagePreviewURL = url
                        }
                    ),
                    imagePreviewURL: $imagePreviewURL
                )
                .installAppEnvironment(models)
            }
        }
        .sheet(isPresented: $showPlacePeopleSheet) {
            if let models = appEnvironmentModels.require("ContentView.placePeopleSheet") {
                ContentPeopleListView(
                    showSidebar: $showPlacePeopleSheet,
                    showVerifySheet: $showCockpitVerifySheet
                )
                .installAppEnvironment(models)
            }
        }
        .mediaPickerPresentation(
            mode: $mediaPickerMode,
            isActive: !isPeopleSheetPresented,
            conversationUIModel: appEnvironmentModels.require("ContentView.mediaPicker")?.conversationUIModel,
            destination: currentMediaDestination
        )
        .modifier(LegacyPrivateMediaConsentAlertModifier(isActive: !isPeopleSheetPresented))
        .sheet(isPresented: Binding(
            get: { imagePreviewURL != nil },
            set: { presenting in
                if !presenting {
                    imagePreviewURL = nil
                }
            }
        )) {
            if let url = imagePreviewURL {
                ImagePreviewView(url: url)
            }
        }
        .voiceAndBluetoothAlerts(
            voiceRecordingVM: voiceRecordingVM,
            appChromeModel: appChromeModel,
            isVoiceAlertPresented: rootVoiceAlertBinding,
            isBluetoothAlertPresented: rootBluetoothAlertBinding
        )
        .alert(
            String(localized: "share_import.review.title", comment: "Title for reviewing content received from the share extension"),
            isPresented: Binding(
                get: { sharedContentImportModel.offer != nil },
                set: { _ in }
            ),
            presenting: sharedContentImportModel.offer
        ) { _ in
            Button(String(localized: "common.cancel"), role: .cancel) {
                sharedContentImportModel.cancel(destination: sharedContentDestination)
            }
            Button(String(localized: "share_import.review.use_in_composer")) {
                guard let importedText = sharedContentImportModel.confirm(
                    destination: sharedContentDestination
                ) else { return }
                // Ensure the target composer is visible when the user confirmed
                // a share handoff from Chats or Settings with no DM open.
                if selectedPrivatePeerID == nil {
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
        } message: { offer in
            let format = String(
                localized: "share_import.review.message",
                comment: "Explains that shared content will replace the named destination's composer and will not be sent automatically"
            )
            let header = String(format: format, offer.destination.displayName)
            Text(verbatim: "\(header)\n\n\(offer.payload.preview)")
        }
        .onDisappear {
            draftModel.cancelAutocompleteDebounce()
            appEnvironmentModels?.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)
            appChromeModel.setPanicPreparation(nil, id: draftModel.id)
        }
        // Hosted at the root so Stealth Mode triple-tap panic wipe works from
        // every root tab (Chats, Nearby, Places, Settings).
        .confirmationDialog(
            Text(
                String(localized: "app_info.settings.danger.panic_confirm_title", defaultValue: "wipe all data?", comment: "Title of the confirmation dialog before a panic wipe")
            ),
            isPresented: $chrome.showPanicConfirmation,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                appChromeModel.panicClearAllData()
            } label: {
                Text(
                    String(localized: "app_info.settings.danger.panic_confirm_action", defaultValue: "wipe everything", comment: "Destructive confirmation button that performs the panic wipe")
                )
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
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
                showsAlertDot: unreadChatsCount > 0
            ),
            SectionNavItem(
                tab: .nearby,
                title: String(localized: "tab.nearby", defaultValue: "Nearby", comment: "Navigation item for Nearby Bluetooth mesh"),
                systemImage: "antenna.radiowaves.left.and.right",
                badgeCount: publicChatModel.unreadMeshMessageCount > 0
                    ? publicChatModel.unreadMeshMessageCount
                    : peerListModel.reachableMeshPeerCount,
                showsAlertDot: publicChatModel.unreadMeshMessageCount > 0
            ),
            SectionNavItem(
                tab: .places,
                title: String(localized: "tab.places", defaultValue: "Places", comment: "Navigation item for Places location channels"),
                systemImage: "globe.americas.fill"
            ),
            SectionNavItem(
                tab: .settings,
                title: String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "Navigation item for Settings"),
                systemImage: "gearshape.fill"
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

    #if os(iOS)
    private func handleSplitLayoutChange(to newSplit: Bool) {
        guard isSplitLayout != newSplit else { return }
        isSplitLayout = newSplit
        showSidebar = SplitTransitionPolicy.showSidebarAfterLayoutChange(
            toSplit: newSplit,
            selectedPrivatePeerID: selectedPrivatePeerID
        )
        if newSplit && showWalkieTalkieSheet {
            showWalkieTalkieSheet = false
            if selectedTab == .nearby {
                nearbyCockpitMode = .walkieTalkie
            }
        }
        syncNearbyViewingState()
    }
    #endif

    @ViewBuilder
    private var adaptiveRootContainer: some View {
        #if os(iOS)
        GeometryReader { proxy in
            let isRTL = layoutDirection == .rightToLeft
            let splitLayout = ContentSplitLayout.resolve(
                isRegularWidth: horizontalSizeClass == .regular,
                width: proxy.size.width,
                height: proxy.size.height,
                leadingInset: proxy.safeAreaInsets.leading,
                trailingInset: proxy.safeAreaInsets.trailing,
                isRightToLeft: isRTL,
                division: ContentSplitLayout.division(in: proxy)
            )
            let flexLayout: ContentFlexLayout? = splitLayout == nil
                ? ContentFlexLayout.resolve(
                    height: proxy.size.height,
                    division: ContentFlexLayout.activeDivision(in: proxy)
                )
                : nil
            let cornerClearance = TopCornerClearance.from(proxy: proxy, isRightToLeft: isRTL)

            tabRootView(
                splitLayout: splitLayout,
                flexLayout: flexLayout,
                cornerClearance: cornerClearance
            )
            .environment(\.isSplitLayout, splitLayout != nil)
            .environment(\.usesWideNavStrip, splitLayout != nil)
            .environment(\.contentFlexLayout, flexLayout)
            .environment(\.topCornerClearance, cornerClearance)
            .onAppear {
                handleSplitLayoutChange(to: splitLayout != nil)
            }
            .onChange(of: splitLayout != nil) { _, newSplit in
                handleSplitLayoutChange(to: newSplit)
            }
        }
        #else
        tabRootView(splitLayout: nil, flexLayout: nil, cornerClearance: .zero)
        #endif
    }

    private func inlinePrivateDetailPane() -> some View {
        InlinePrivateDetailPane(
            showSidebar: $showSidebar,
            draftModel: draftModel,
            imagePreviewURL: $imagePreviewURL,
            windowCountPrivate: $windowCountPrivate,
            isAtBottomPrivate: $isAtBottomPrivate,
            isTextFieldFocused: $isTextFieldFocused,
            voiceRecordingVM: voiceRecordingVM,
            showWalkieTalkieSheet: $showWalkieTalkieSheet,
            headerHeight: headerHeight,
            onSendMessage: sendMessage,
            mediaPickerMode: $mediaPickerMode
        )
    }

    private func tabRootView(
        splitLayout: ContentSplitLayout?,
        flexLayout: ContentFlexLayout?,
        cornerClearance: TopCornerClearance
    ) -> some View {
        Group {
            switch selectedTab {
            case .chats:
                let inbox = ChatsInboxView(
                    navItems: rootNavItems,
                    onSelectTab: selectRootTab,
                    onOpenAddFriend: { showAddFriendSheet = true },
                    onOpenCreateGroup: { showCreateGroupSheet = true },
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
                                    onOpenAddFriend: { showAddFriendSheet = true },
                                    onOpenCreateGroup: { showCreateGroupSheet = true }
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
                        mainContent(
                            onBack: nil,
                            placeTitle: nil,
                            placeChannel: nil,
                            splitLayout: layout,
                            flexLayout: nil
                        )
                        .frame(width: layout.leadingWidth)
                        .environment(\.topCornerClearance, cornerClearance.forLeadingPane)

                        ContentColumnGap(width: layout.gapWidth)

                        Group {
                            if selectedPrivatePeerID != nil {
                                inlinePrivateDetailPane()
                            } else {
                                NearbyCockpitPane(
                                    mode: $nearbyCockpitMode,
                                    showSidebar: $showSidebar,
                                    showVerifySheet: $showCockpitVerifySheet,
                                    voiceRecordingVM: voiceRecordingVM
                                )
                            }
                        }
                        .frame(width: layout.trailingWidth)
                        .environment(\.topCornerClearance, cornerClearance.forTrailingPane)
                    }
                } else {
                    mainContent(
                        onBack: nil,
                        placeTitle: nil,
                        placeChannel: nil,
                        splitLayout: nil,
                        flexLayout: flexLayout
                    )
                }

            case .places:
                PlacesTabView(
                    navItems: rootNavItems,
                    onSelectTab: selectRootTab,
                    activeLocationChannel: $activePlaceChannel,
                    activeLocationTitle: $activePlaceTitle,
                    splitLayout: splitLayout
                ) { channel in
                    let placeName = locationChannelsModel.displayTitle(
                        for: channel,
                        explicitTitle: activePlaceTitle
                    )
                    mainContent(
                        onBack: {
                            activePlaceMode = .chat
                            activePlaceChannel = nil
                            activePlaceTitle = nil
                        },
                        placeTitle: placeName,
                        placeChannel: channel,
                        splitLayout: splitLayout,
                        flexLayout: flexLayout
                    )
                } townSquareTrailing: { channel in
                    if selectedPrivatePeerID != nil {
                        inlinePrivateDetailPane()
                    } else {
                        PlaceFeedTrailingPane(
                            channel: channel,
                            onOpenPeople: { showPlacePeopleSheet = true }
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
    }

    /// Matrix: classic opaque bars with dividers. Glass on iOS 17+/macOS 14+:
    /// full-bleed message list scrolling underneath floating chrome overlays
    /// with explicit scroll content margins, avoiding SwiftUI `.safeAreaInset`
    /// double top-insetting on iOS while preserving full-bleed translucency.
    /// Older OS versions without `.contentMargins` keep single-level
    /// `.safeAreaInset` so programmatic `scrollTo` targets still clear the bar.
    @ViewBuilder
    private func mainContent(
        onBack: (() -> Void)?,
        placeTitle: String?,
        placeChannel: GeohashChannel?,
        splitLayout: ContentSplitLayout? = nil,
        flexLayout: ContentFlexLayout? = nil
    ) -> some View {
        let isTownSquareBookSplit = splitLayout != nil && placeChannel != nil
        let isShowingPlaceFeed = placeChannel != nil && !isTownSquareBookSplit && activePlaceMode == .feed
        let modeBinding: Binding<PlaceRoomMode>? = (placeChannel != nil && !isTownSquareBookSplit) ? $activePlaceMode : nil

        if let flex = flexLayout, splitLayout == nil, !isShowingPlaceFeed, selectedPrivatePeerID == nil {
            // Flex / Tabletop posture: header + readable timeline above the
            // horizontal fold; composer resting flat below the crease.
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    headerView(onBack: onBack, placeTitle: placeTitle, placeMode: modeBinding, isBookSplit: false)
                    publicMessageList
                        .background(usesGlassLayout ? Color.clear : palette.background)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(height: flex.topHeight)

                ContentRowGap(height: flex.gapHeight)

                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    composerView
                }
                .frame(height: flex.bottomHeight)
            }
        } else if usesGlassLayout {
            Group {
                if let placeChannel, isShowingPlaceFeed {
                    PlaceFeedView(
                        channel: placeChannel,
                        senderNickname: appChromeModel.nickname,
                        board: appChromeModel.boardManager,
                        isTeleported: locationChannelsModel.teleported,
                        searchQuery: isPublicSearchPresented ? publicSearchQuery : "",
                        topContentInset: glassTopContentInset,
                        usesOverlayChrome: true
                    )
                } else {
                    publicMessageList
                }
            }
            .overlay(alignment: .top) {
                headerView(onBack: onBack, placeTitle: placeTitle, placeMode: modeBinding, isBookSplit: splitLayout != nil)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        if abs(topChromeHeight - height) > 0.5 {
                            topChromeHeight = height
                        }
                    }
            }
            .overlay(alignment: .bottom) {
                if selectedPrivatePeerID == nil && !isShowingPlaceFeed {
                    composerView
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            if abs(bottomChromeHeight - height) > 0.5 {
                                bottomChromeHeight = height
                            }
                        }
                }
            }
        } else {
            VStack(spacing: 0) {
                headerView(onBack: onBack, placeTitle: placeTitle, placeMode: modeBinding, isBookSplit: splitLayout != nil)

                if let placeChannel, isShowingPlaceFeed {
                    PlaceFeedView(
                        channel: placeChannel,
                        senderNickname: appChromeModel.nickname,
                        board: appChromeModel.boardManager,
                        isTeleported: locationChannelsModel.teleported,
                        searchQuery: isPublicSearchPresented ? publicSearchQuery : "",
                        topContentInset: 0,
                        usesOverlayChrome: false
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    publicMessageList
                        .background(palette.background)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if selectedPrivatePeerID == nil {
                        composerView
                    }
                }
            }
        }
    }

    private var activePublicSearchMessageID: String? {
        guard isPublicSearchPresented,
              let idx = publicSearchMatchIndex,
              publicSearchMatches.indices.contains(idx) else { return nil }
        return publicSearchMatches[idx]
    }

    private func schedulePublicSearch(for query: String, jumpToLatest: Bool = true) {
        publicSearchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPublicSearchPresented, !trimmed.isEmpty else {
            publicSearchMatches = []
            publicSearchMatchIndex = nil
            return
        }
        let previousActiveID = activePublicSearchMessageID
        publicSearchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, isPublicSearchPresented else { return }
            let latest = appEnvironmentModels.require("ContentView.publicSearchQuery").map {
                MessageInteractionCodec.matchingMessageIDs(in: $0.publicChatModel.messages, query: query)
            } ?? []
            publicSearchMatches = latest
            if latest.isEmpty {
                publicSearchMatchIndex = nil
            } else if jumpToLatest {
                publicSearchMatchIndex = latest.count - 1
                publicSearchJumpNonce &+= 1
            } else if let previousActiveID, let keptIndex = latest.firstIndex(of: previousActiveID) {
                publicSearchMatchIndex = keptIndex
            } else {
                publicSearchMatchIndex = min(publicSearchMatchIndex ?? (latest.count - 1), latest.count - 1)
            }
        }
    }

    private func headerView(
        onBack: (() -> Void)?,
        placeTitle: String?,
        placeMode: Binding<PlaceRoomMode>?,
        isBookSplit: Bool = false
    ) -> some View {
        let matches = publicSearchMatches
        return VStack(spacing: 0) {
            ContentHeaderView(
                showSidebar: $showSidebar,
                navItems: rootNavItems,
                onSelectTab: selectRootTab,
                onBack: onBack,
                placeTitle: placeTitle,
                placeMode: placeMode,
                isSearchActive: isPublicSearchPresented,
                onToggleSearch: {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isPublicSearchPresented.toggle()
                        if !isPublicSearchPresented {
                            publicSearchTask?.cancel()
                            publicSearchQuery = ""
                            publicSearchMatches = []
                            publicSearchMatchIndex = nil
                        }
                    }
                },
                onOpenWalkieTalkie: {
                    isTextFieldFocused = false
                    if isBookSplit && selectedTab == .nearby && selectedPrivatePeerID == nil {
                        nearbyCockpitMode = .walkieTalkie
                    } else {
                        showWalkieTalkieSheet = true
                    }
                },
                onPeopleTap: isBookSplit && selectedTab == .nearby
                    ? {
                        if selectedPrivatePeerID != nil {
                            privateConversationModel.endConversation()
                        }
                        nearbyCockpitMode = .peers
                    }
                    : nil
            )

            if isPublicSearchPresented {
                let publicMessages = appEnvironmentModels.require("ContentView.publicSearchQuery")?.publicChatModel.messages ?? []
                let timelineToken = "\(String(describing: locationChannelsModel.selectedChannel))|\(publicMessages.count)|\(publicMessages.first?.id ?? "")|\(publicMessages.last?.id ?? "")|\(publicMessages.last?.content.utf8.count ?? 0)"
                ChatSearchBar(
                    query: $publicSearchQuery,
                    matchCount: matches.count,
                    activeMatchIndex: publicSearchMatchIndex,
                    onPrevious: {
                        guard !matches.isEmpty else { return }
                        if let current = publicSearchMatchIndex {
                            publicSearchMatchIndex = (current - 1 + matches.count) % matches.count
                        } else {
                            publicSearchMatchIndex = matches.count - 1
                        }
                        publicSearchJumpNonce &+= 1
                    },
                    onNext: {
                        guard !matches.isEmpty else { return }
                        if let current = publicSearchMatchIndex {
                            publicSearchMatchIndex = (current + 1) % matches.count
                        } else {
                            publicSearchMatchIndex = 0
                        }
                        publicSearchJumpNonce &+= 1
                    },
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            publicSearchTask?.cancel()
                            isPublicSearchPresented = false
                            publicSearchQuery = ""
                            publicSearchMatches = []
                            publicSearchMatchIndex = nil
                        }
                    }
                )
                .onChange(of: publicSearchQuery) { _, newQuery in
                    schedulePublicSearch(for: newQuery, jumpToLatest: true)
                }
                .onChange(of: timelineToken) { _, _ in
                    schedulePublicSearch(for: publicSearchQuery, jumpToLatest: false)
                }
            }

            // Failed-wipe outranks connectivity: "your data may still be
            // here" matters more than "the radio is off".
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
    }

    private var usesOverlayChrome: Bool {
        usesGlassLayout
    }

    private var glassTopContentInset: CGFloat {
        guard usesOverlayChrome else { return 0 }
        return topChromeHeight > 0 ? topChromeHeight : headerHeight + 4
    }

    private var glassBottomContentInset: CGFloat {
        guard usesOverlayChrome, selectedPrivatePeerID == nil else { return 0 }
        return bottomChromeHeight > 0 ? bottomChromeHeight : 58
    }

    private var publicMessageList: some View {
        PublicMessageListView(
            isAtBottom: $isAtBottomPublic,
            imagePreviewURL: $imagePreviewURL,
            windowCountPublic: $windowCountPublic,
            showSidebar: $showSidebar,
            isTextFieldFocused: $isTextFieldFocused,
            topContentInset: glassTopContentInset,
            bottomContentInset: glassBottomContentInset,
            highlightedMessageID: activePublicSearchMessageID,
            jumpRequestID: publicSearchJumpNonce
        )
    }

    private var composerView: some View {
        ContentComposerView(
            draftModel: draftModel,
            isTextFieldFocused: $isTextFieldFocused,
            voiceRecordingVM: voiceRecordingVM,
            onSendMessage: sendMessage,
            mediaPickerMode: $mediaPickerMode
        )
    }

    private func sendMessage() {
        guard let models = appEnvironmentModels.require("ContentView.sendMessage") else { return }
        guard let trimmed = draftModel.takeMessageToSend() else { return }
        models.composerAutocompleteModel.dismissAutocomplete(ownerID: draftModel.id)

        let uiModel = models.conversationUIModel
        DispatchQueue.main.async {
            uiModel.sendMessage(trimmed)
        }
    }
}
