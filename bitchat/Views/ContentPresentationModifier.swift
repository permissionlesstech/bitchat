//
// ContentPresentationModifier.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

/// Window-owned presentation requests shared by the root, inline panes and
/// vertical rail. The private conversation itself lives in its feature model.
struct ContentSheetState {
    var showSidebar = false
    var showPlacesProfile = false
    var showPlacesGlobePicker = false
    var showWalkieTalkie = false
    var showPlacePeople = false
    var showCockpitVerification = false
    var showAddFriend = false
    var showCreateGroup = false
    var showOnboarding = false
    var isImagePreviewPresented = false
    var mediaPickerMode: MediaPickerMode?

    /// Clears People sheets that would otherwise stay presented over a
    /// destination Place room after a geohash link or deep link closes an open DM.
    mutating func dismissForPlaceRoomNavigation() {
        showSidebar = false
        showPlacePeople = false
    }
}

/// One presenter per window keeps the order of the root sheets, competing
/// alerts and deferred transitions independent of the currently visible tab.
@MainActor
struct ContentPresentationModifier: ViewModifier {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(SharedContentImportModel.self) private var sharedContentImportModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingRootOpenConversationPeerID: PeerID? = nil
    @State private var activeChildModalIDs: Set<UUID> = []

    @Binding var sheets: ContentSheetState
    @Binding var selectedTab: AppRootTab
    @Binding var isSplitLayout: Bool
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var isAtBottomPrivate: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    let draftModel: ComposerDraftModel
    let voiceRecordingVM: VoiceRecordingViewModel
    let headerHeight: CGFloat
    let sharedContentDestination: SharedContentDestination
    let onSendMessage: () -> Void
    let onConfirmShareImport: (String) -> Void

    private var selectedPrivatePeerID: PeerID? {
        privateConversationModel.selectedPeerID
    }

    private var isPeopleSheetPresented: Bool {
        PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
            isSplitLayout: isSplitLayout,
            showWalkieTalkieSheet: sheets.showWalkieTalkie,
            isRootImagePreviewPresented: sheets.isImagePreviewPresented,
            showSidebar: sheets.showSidebar,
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
        includingVoiceAlert: Bool,
        includingShareImportAlert: Bool = true
    ) -> ContentRootModalPresentationState {
        ContentRootModalPresentationState(
            appChromeModel: appChromeModel,
            isPeopleSheetPresented: isPeopleSheetPresented,
            isSenderProfilePresented: !activeChildModalIDs.isEmpty,
            isImagePreviewPresented: sheets.isImagePreviewPresented,
            isVoiceAlertPresented: includingVoiceAlert && voiceRecordingVM.showAlert,
            isMediaPickerPresented: sheets.mediaPickerMode != nil,
            isOnboardingPresented: sheets.showOnboarding,
            isWalkieTalkiePresented: sheets.showWalkieTalkie,
            isLegacyConsentPresented: !isPeopleSheetPresented
                && appEnvironmentModels?.conversationUIModel.legacyPrivateMediaConsentRequest != nil,
            isShareImportAlertPresented: includingShareImportAlert
                && !isPeopleSheetPresented
                && sharedContentImportModel.offer != nil,
            isAuxiliarySheetPresented: sheets.showAddFriend
                || sheets.showCreateGroup
                || sheets.showPlacePeople
        )
    }

    private var hasRootModalPresentation: Bool {
        rootModalPresentationState(
            includingVoiceAlert: true,
            includingShareImportAlert: true
        ).hasPresentation
    }

    /// The voice alert cannot defer to itself or lower-priority alerts: its own
    /// binding must keep reporting `true` while it is the presented modal.
    private var hasRootModalPresentationBesidesVoiceAlert: Bool {
        rootModalPresentationState(
            includingVoiceAlert: false,
            includingShareImportAlert: false
        ).hasPresentation
    }

    /// Root share-import review alerts defer whenever the people/DM sheet or
    /// any higher-priority root modal is presented; `ContentPeopleSheetView`
    /// hosts its own copy while a DM or people sheet is up.
    private var isRootShareImportAlertActive: Bool {
        scenePhase == .active
            && !rootModalPresentationState(
                includingVoiceAlert: true,
                includingShareImportAlert: false
            ).hasPresentation
    }

    private var rootBluetoothAlertBinding: Binding<Bool> {
        Binding(
            get: {
                scenePhase == .active
                    && appChromeModel.showBluetoothAlert
                    && !appChromeModel.isFriendInviteHoldingAlerts
                    && !hasRootModalPresentation
            },
            set: { isPresented in
                // The invite check keeps the alert due: when an invite closes
                // it, that is not the user dismissing it.
                guard !isPresented,
                      scenePhase == .active,
                      !appChromeModel.isFriendInviteHoldingAlerts,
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

    private var peopleSheetBinding: Binding<Bool> {
        Binding(
            get: { isPeopleSheetPresented },
            set: { presented in
                guard !presented else { return }
                sheets.showSidebar = false
                if PeopleSheetPresentationPolicy.shouldClearContactDetailOnPeopleSheetDismiss(
                    scenePhase: scenePhase,
                    isBluetoothAlertPresented: appChromeModel.showBluetoothAlert,
                    isVoiceAlertPresented: voiceRecordingVM.showAlert,
                    isShareImportAlertPresented: sharedContentImportModel.offer != nil,
                    isSplitLayout: isSplitLayout,
                    selectedPrivatePeerID: selectedPrivatePeerID
                ) {
                    appChromeModel.clearFingerprint()
                }
                // A layout transition or alert can dismiss the sheet while
                // the conversation remains open in the new presentation.
                if PeopleSheetPresentationPolicy.shouldEndConversationOnSheetDismiss(
                    scenePhase: scenePhase,
                    isBluetoothAlertPresented: appChromeModel.showBluetoothAlert,
                    isVoiceAlertPresented: voiceRecordingVM.showAlert,
                    isShareImportAlertPresented: sharedContentImportModel.offer != nil,
                    isSplitLayout: isSplitLayout
                ) {
                    privateConversationModel.endConversation()
                }
            }
        )
    }

    private var contactDetailBinding: Binding<Bool> {
        Binding(
            get: {
                PeopleSheetPresentationPolicy.shouldPresentRootContactDetailSheet(
                    showingContactFor: appChromeModel.showingFingerprintFor,
                    isPeopleSheetPresented: isPeopleSheetPresented,
                    showWalkieTalkieSheet: sheets.showWalkieTalkie
                )
            },
            set: { presented in
                if !presented { appChromeModel.clearFingerprint() }
            }
        )
    }

    private func openPendingConversation() {
        guard let peerID = pendingRootOpenConversationPeerID else { return }
        pendingRootOpenConversationPeerID = nil
        privateConversationModel.openConversation(for: peerID)
        if !isSplitLayout {
            sheets.showSidebar = true
        }
    }

    func body(content: Content) -> some View {
        @Bindable var chrome = appChromeModel
        content
            .environment(\.reportChildModalPresentation, ChildModalPresentationAction { id, presented in
                if presented {
                    activeChildModalIDs.insert(id)
                } else {
                    activeChildModalIDs.remove(id)
                }
            })
            .onChange(of: appChromeModel.panicResetToken) { _, _ in
                pendingRootOpenConversationPeerID = nil
            }
            .sheet(isPresented: peopleSheetBinding) {
                if let models = appEnvironmentModels.require("ContentView.peopleSheet") {
                    ContentPeopleSheetView(
                        showSidebar: $sheets.showSidebar,
                        draftModel: draftModel,
                        windowCountPrivate: $windowCountPrivate,
                        isAtBottomPrivate: $isAtBottomPrivate,
                        isTextFieldFocused: isTextFieldFocused,
                        voiceRecordingVM: voiceRecordingVM,
                        headerHeight: headerHeight,
                        onSendMessage: onSendMessage,
                        mediaPickerMode: $sheets.mediaPickerMode,
                        onConfirmShareImport: onConfirmShareImport
                    )
                    // Sheets + NavigationStack can drop inherited EnvironmentObjects on
                    // some iOS versions (#1558). Re-inject every model the sheet tree
                    // reads so ContentPeopleListView / PrivateMessageListView never crash.
                    .installAppEnvironment(models)
                    #if os(iOS)
                    .presentationSizing(.page)
                    #endif
                }
            }
            .sheet(isPresented: $sheets.showAddFriend) {
                AddFriendSheet { _ in
                    selectedTab = .chats
                }
                .environment(appChromeModel)
            }
            .sheet(isPresented: $sheets.showOnboarding, onDismiss: {
                OnboardingState.markCompleted()
                viewServices.notificationService.requestAuthorization()
            }) {
                OnboardingSheetView { openAddFriend in
                    if openAddFriend {
                        Task { @MainActor in
                            sheets.showAddFriend = true
                        }
                    }
                }
                .environment(appChromeModel)
                .environment(locationChannelsModel)
            }
            .sheet(isPresented: $sheets.showCreateGroup) {
                CreateGroupSheet(
                    onRequestAddFriend: { sheets.showAddFriend = true },
                    onGroupCreated: { selectedTab = .chats }
                )
                .environment(peerListModel)
            }
            .sheet(isPresented: $sheets.showWalkieTalkie) {
                if let models = appEnvironmentModels.require("ContentView.walkieTalkieSheet") {
                    WalkieTalkieSheetView(
                        voiceRecordingVM: voiceRecordingVM,
                        services: models.viewServices
                    )
                        .installAppEnvironment(models)
                        #if os(iOS)
                        .presentationDetents(WalkieTalkieSheetView.iOSPresentationDetents)
                        .presentationDragIndicator(.visible)
                        #endif
                }
            }
            .sheet(isPresented: contactDetailBinding, onDismiss: openPendingConversation) {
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
                            }
                        )
                    )
                    .installAppEnvironment(models)
                }
            }
            .sheet(isPresented: $sheets.showPlacePeople) {
                if let models = appEnvironmentModels.require("ContentView.placePeopleSheet") {
                    ContentPeopleListView(
                        showSidebar: $sheets.showPlacePeople,
                        showVerifySheet: $sheets.showCockpitVerification
                    )
                    .installAppEnvironment(models)
                }
            }
            .modifier(PendingFriendInviteSheet(
                // The panic confirmation is not in the modal state. The sheet
                // would close it, so the link waits.
                isActive: !hasRootModalPresentation
                    && !appChromeModel.showPanicConfirmation,
                onInviteAccepted: { _ in selectedTab = .chats }
            ))
            .mediaPickerPresentation(
                mode: $sheets.mediaPickerMode,
                isActive: !isPeopleSheetPresented,
                conversationUIModel: appEnvironmentModels.require("ContentView.mediaPicker")?.conversationUIModel,
                destination: currentMediaDestination
            )
            .modifier(LegacyPrivateMediaConsentAlertModifier(isActive: !isPeopleSheetPresented))
            .imagePreviewHost(isPresented: $sheets.isImagePreviewPresented)
            .voiceAndBluetoothAlerts(
                voiceRecordingVM: voiceRecordingVM,
                appChromeModel: appChromeModel,
                isVoiceAlertPresented: rootVoiceAlertBinding,
                isBluetoothAlertPresented: rootBluetoothAlertBinding
            )
            .modifier(
                SharedContentImportAlertModifier(
                    isActive: isRootShareImportAlertActive,
                    destination: sharedContentDestination,
                    onConfirm: onConfirmShareImport
                )
            )
            // Hosted at the root so Stealth Mode triple-tap panic wipe works from
            // every root tab (Chats, Nearby, Places, Settings). Use `.alert` instead
            // of `.confirmationDialog` so regular-width displays always show Cancel.
            .alert(
                String(localized: "app_info.settings.danger.panic_confirm_title", defaultValue: "Wipe all data?", comment: "Title of the confirmation dialog before a panic wipe"),
                isPresented: $chrome.showPanicConfirmation
            ) {
                Button(role: .destructive) {
                    appChromeModel.panicClearAllData()
                } label: {
                    Text(
                        String(localized: "app_info.settings.danger.panic_confirm_action", defaultValue: "Wipe Everything", comment: "Destructive confirmation button that performs the panic wipe")
                    )
                }
                Button(String(localized: "common.cancel"), role: .cancel) {}
            }
    }
}
