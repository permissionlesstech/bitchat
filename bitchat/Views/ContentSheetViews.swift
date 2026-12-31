import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ContentPeopleSheetModalPresentationState {
    var isImagePreviewPresented = false
    var isVerificationSheetPresented = false
    var isContactDetailPresented = false
    var isSenderProfilePresented = false
    var legacyPrivateMediaConsentRequest: LegacyPrivateMediaConsentRequest? = nil
    var isVoiceAlertPresented = false
    var isShareImportAlertPresented = false
    var isMediaPickerPresented = false
    var isWalkieTalkiePresented = false

    var hasPresentation: Bool {
        isImagePreviewPresented
            || isVerificationSheetPresented
            || isContactDetailPresented
            || isSenderProfilePresented
            || legacyPrivateMediaConsentRequest != nil
            || isVoiceAlertPresented
            || isShareImportAlertPresented
            || isMediaPickerPresented
            || isWalkieTalkiePresented
    }
}

struct ContentPeopleSheetView: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(SharedContentImportModel.self) private var sharedContentImportModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.scenePhase) private var scenePhase

    @Binding var showSidebar: Bool
    let draftModel: ComposerDraftModel
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var isAtBottomPrivate: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var voiceRecordingVM: VoiceRecordingViewModel
    @State private var showVerifySheet = false
    @State private var showWalkieTalkieSheet = false
    @State private var isImagePreviewPresented = false
    @State private var activeChildModalIDs: Set<UUID> = []
    @ThemedPalette private var palette

    let headerHeight: CGFloat
    let onSendMessage: () -> Void
    @Binding var mediaPickerMode: MediaPickerMode?
    var onConfirmShareImport: (String) -> Void = { _ in }

    private var sharedContentDestination: SharedContentDestination {
        SharedContentDestination.resolve(
            selectedPrivatePeerID: privateConversationModel.selectedPeerID,
            privateDisplayName: privateConversationModel.selectedHeaderState?.displayName,
            activeChannel: locationChannelsModel.selectedChannel
        )
    }

    private func modalPresentationState(
        includingVoiceAlert: Bool,
        includingShareImportAlert: Bool = true
    ) -> ContentPeopleSheetModalPresentationState {
        ContentPeopleSheetModalPresentationState(
            isImagePreviewPresented: isImagePreviewPresented,
            isVerificationSheetPresented: showVerifySheet,
            isContactDetailPresented: appChromeModel.showingFingerprintFor != nil,
            isSenderProfilePresented: !activeChildModalIDs.isEmpty,
            legacyPrivateMediaConsentRequest:
                conversationUIModel.legacyPrivateMediaConsentRequest,
            isVoiceAlertPresented: includingVoiceAlert && voiceRecordingVM.showAlert,
            isShareImportAlertPresented:
                includingShareImportAlert && sharedContentImportModel.offer != nil,
            isMediaPickerPresented: mediaPickerMode != nil,
            isWalkieTalkiePresented: showWalkieTalkieSheet
        )
    }

    private var hasModalPresentation: Bool {
        modalPresentationState(
            includingVoiceAlert: true,
            includingShareImportAlert: true
        ).hasPresentation
    }

    /// The voice alert cannot defer to itself or lower-priority alerts: its own
    /// binding must keep reporting `true` while it is the presented modal.
    private var hasModalPresentationBesidesVoiceAlert: Bool {
        modalPresentationState(
            includingVoiceAlert: false,
            includingShareImportAlert: false
        ).hasPresentation
    }

    /// Share-import review alerts defer to sheets/covers, legacy consent, and
    /// voice alerts, while outranking the lower-priority Bluetooth alert.
    private var isShareImportAlertActive: Bool {
        scenePhase == .active
            && !modalPresentationState(
                includingVoiceAlert: true,
                includingShareImportAlert: false
            ).hasPresentation
    }

    private var bluetoothAlertBinding: Binding<Bool> {
        Binding(
            get: {
                scenePhase == .active
                    && appChromeModel.showBluetoothAlert
                    && !appChromeModel.isFriendInviteHoldingAlerts
                    && !hasModalPresentation
            },
            set: { isPresented in
                guard !isPresented,
                      scenePhase == .active,
                      !appChromeModel.isFriendInviteHoldingAlerts,
                      !hasModalPresentation else {
                    return
                }
                Task { @MainActor in
                    appChromeModel.dismissBluetoothAlert()
                }
            }
        )
    }

    /// Voice recording happens inside this sheet, so its error alert must
    /// present from here as well: the root copy defers whenever this sheet
    /// is up, exactly like the Bluetooth alert above. Presenting from the
    /// root instead would force-dismiss the sheet and end the conversation.
    private var voiceAlertBinding: Binding<Bool> {
        Binding(
            get: {
                scenePhase == .active
                    && voiceRecordingVM.showAlert
                    && !hasModalPresentationBesidesVoiceAlert
            },
            set: { isPresented in
                guard !isPresented,
                      scenePhase == .active,
                      !hasModalPresentationBesidesVoiceAlert else {
                    return
                }
                Task { @MainActor in
                    voiceRecordingVM.showAlert = false
                }
            }
        )
    }

    var body: some View {
        Group {
            if privateConversationModel.selectedPeerID != nil {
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
                    mediaPickerMode: $mediaPickerMode
                )
            } else {
                ContentPeopleListView(
                    showSidebar: $showSidebar,
                    showVerifySheet: $showVerifySheet
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { appChromeModel.showingFingerprintFor != nil && (showSidebar || privateConversationModel.selectedPeerID != nil) },
            set: { isPresented in
                if !isPresented {
                    appChromeModel.clearFingerprint()
                }
            }
        )) {
            if let peerID = appChromeModel.showingFingerprintFor,
               let models = appEnvironmentModels.require("ContentPeopleSheetView.contactDetail") {
                let activeDM = privateConversationModel.selectedPeerID
                let isInDirectChat = activeDM != nil && activeDM?.isGroup == false
                ContactDetailSheet(
                    peerID: peerID,
                    conversationPeerID: isInDirectChat ? activeDM : nil,
                    isInDirectChat: isInDirectChat,
                    actions: isInDirectChat
                        ? ContactDetailActions()
                        : ContactDetailActions(
                            onDirectMessage: {
                                privateConversationModel.openConversation(for: peerID)
                            }
                        )
                )
                .installAppEnvironment(models)
            }
        }
        // This sheet covers the root header where the connectivity
        // banner lives; a person sitting in the people list or a DM
        // would otherwise get no persistent signal that the radio is
        // off or tor is stalled. Mirror it here. A DM or hybrid group
        // that routes over Nostr shows its own Tor banner, so leave
        // Tor to it then.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let issue = ConnectivityIssue.resolveForPeopleSheet(
                bluetoothState: appChromeModel.bluetoothState,
                torBlocked: appChromeModel.torBlocked,
                openChatRoutesOverNostr: privateConversationModel.selectedPeerID != nil
                    && privateConversationModel.selectedHeaderState?.routesOverNostr == true
            ) {
                ConnectivityStatusBanner(issue: issue)
            }
        }
        .environment(\.composerDraftModel, draftModel)
        .environment(\.reportChildModalPresentation, ChildModalPresentationAction { id, presented in
            if presented {
                activeChildModalIDs.insert(id)
            } else {
                activeChildModalIDs.remove(id)
            }
        })
        .foregroundColor(palette.primary)
        .modifier(LegacyPrivateMediaConsentAlertModifier(isActive: true))
        .modifier(PendingFriendInviteSheet(isActive: !hasModalPresentation))
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
        .mediaPickerPresentation(
            mode: $mediaPickerMode,
            isActive: showSidebar || privateConversationModel.selectedPeerID != nil,
            conversationUIModel: conversationUIModel,
            destination: MediaDestination.from(
                selectedPeerID: privateConversationModel.selectedPeerID,
                activeChannel: locationChannelsModel.selectedChannel
            )
        )
        .imagePreviewHost(isPresented: $isImagePreviewPresented)
        .voiceAndBluetoothAlerts(
            voiceRecordingVM: voiceRecordingVM,
            appChromeModel: appChromeModel,
            isVoiceAlertPresented: voiceAlertBinding,
            isBluetoothAlertPresented: bluetoothAlertBinding
        )
        .modifier(
            SharedContentImportAlertModifier(
                isActive: isShareImportAlertActive,
                destination: sharedContentDestination,
                onConfirm: onConfirmShareImport
            )
        )
    }
}

struct ContentPeopleListView: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette

    private var bridgeService: BridgeService { viewServices.bridgeService }

    @Binding var showSidebar: Bool
    @Binding var showVerifySheet: Bool
    var isEmbedded: Bool = false
    @State private var searchQuery = ""

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var totalRosterCount: Int {
        if case .location = locationChannelsModel.selectedChannel {
            return peerListModel.geohashPeople.count + peerListModel.recentChatRows.count
        }
        return peerListModel.meshRows.count
            + bridgeService.bridgedParticipants.count
            + peerListModel.groupRows.count
            + peerListModel.recentChatRows.count
    }

    private var shouldShowSearchBar: Bool {
        totalRosterCount >= PeopleRowMetrics.searchBarThreshold || !searchQuery.isEmpty
    }

    private var hasSearchMatches: Bool {
        let query = trimmedSearchQuery
        guard !query.isEmpty else { return true }
        if case .location = locationChannelsModel.selectedChannel {
            return peerListModel.geohashPeople.contains { $0.displayName.localizedCaseInsensitiveContains(query) }
                || peerListModel.recentChatRows.contains { $0.displayName.localizedCaseInsensitiveContains(query) }
        }
        return peerListModel.meshRows.contains { $0.displayName.localizedCaseInsensitiveContains(query) }
            || bridgeService.bridgedParticipants.contains { $0.displayName.localizedCaseInsensitiveContains(query) }
            || peerListModel.groupRows.contains { $0.name.localizedCaseInsensitiveContains(query) }
            || peerListModel.recentChatRows.contains { $0.displayName.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        let activeChannelID = ConversationID(channelID: locationChannelsModel.selectedChannel)
        let content = VStack(spacing: 0) {
            if !isEmbedded {
                ThemedSheetHeader(
                    title: peopleSheetTitle,
                    subtitle: peopleSheetSubtitle,
                    trailing: {
                        if case .mesh = locationChannelsModel.selectedChannel {
                            TopBarIconButton(
                                systemImage: "qrcode",
                                accessibilityLabel: String(localized: "content.accessibility.verification", comment: "Accessibility label for the verification QR button"),
                                action: { showVerifySheet = true }
                            )
                            .help(String(localized: "content.help.verification", comment: "Help text for verification button"))
                            .accessibilityIdentifier("bitchat.peers.verify_qr")
                        }
                    },
                    onClose: {
                        withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                            dismiss()
                            showSidebar = false
                            showVerifySheet = false
                            privateConversationModel.endConversation()
                        }
                    }
                )
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if shouldShowSearchBar {
                        PeopleSearchBar(
                            query: $searchQuery,
                            placeholder: String(
                                localized: "people.search.placeholder",
                                defaultValue: "Filter people",
                                comment: "Search bar placeholder inside the People list sheet"
                            )
                        )
                    }

                    if !hasSearchMatches {
                        PeopleEmptyCard(
                            icon: "magnifyingglass",
                            tint: palette.secondary,
                            title: String(
                                localized: "people.search.no_results",
                                defaultValue: "No matching people",
                                comment: "Empty state shown when filtering the People sheet matches nobody"
                            )
                        )
                    } else if case .location = locationChannelsModel.selectedChannel {
                        GeohashPeopleList(
                            onTapPerson: {
                                if !isEmbedded {
                                    showSidebar = true
                                }
                            },
                            searchQuery: searchQuery
                        )
                        // Skip re-rendering the roster when this view
                        // refreshes for models the list doesn't read.
                        .equatable()
                        // Direct conversations survive channel switches; the
                        // geoDM someone opened from another cell must stay
                        // reachable here too.
                        RecentChatList(
                            chats: peerListModel.recentChatRows,
                            onTapChat: { peerID in
                                peerListModel.startConversation(with: peerID)
                                if !isEmbedded {
                                    showSidebar = true
                                }
                            },
                            searchQuery: searchQuery
                        )
                    } else {
                        MeshPeerList(
                            onTapPeer: { peerID in
                                peerListModel.startConversation(with: peerID)
                                if !isEmbedded {
                                    showSidebar = true
                                }
                            },
                            onShowFingerprint: { peerID in
                                appChromeModel.showFingerprint(for: peerID)
                            },
                            onToggleBlock: { peer in
                                let uiModel = appEnvironmentModels.require("ContentPeopleListView.onToggleBlock")?.conversationUIModel
                                if peer.isBlocked {
                                    uiModel?.unblock(peerID: peer.peerID, displayName: peer.displayName)
                                } else {
                                    uiModel?.block(
                                        peerID: peer.peerID,
                                        displayName: peer.displayName,
                                        from: .publicChannel(.mesh)
                                    )
                                }
                            },
                            searchQuery: searchQuery
                        )
                        // People in this area but beyond radio range, and
                        // private groups: one sheet for the whole room.
                        BridgePeopleList(searchQuery: searchQuery)
                        GroupChatList(
                            groups: peerListModel.groupRows,
                            onTapGroup: { peerID in
                                peerListModel.startConversation(with: peerID)
                                if !isEmbedded {
                                    showSidebar = true
                                }
                            },
                            searchQuery: searchQuery
                        )
                        // Conversations with people no roster above lists
                        // anymore — without this, a read DM from an offline
                        // non-favorite had no row anywhere in the UI.
                        RecentChatList(
                            chats: peerListModel.recentChatRows,
                            onTapChat: { peerID in
                                peerListModel.startConversation(with: peerID)
                                if !isEmbedded {
                                    showSidebar = true
                                }
                            },
                            searchQuery: searchQuery
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 24)
                // Full width even when every row is narrow (empty mesh, no
                // groups): without this the VStack hugs its widest child and
                // the ScrollView centers it — headers and empty states
                // floated mid-screen on iPhone.
                .frame(maxWidth: .infinity, alignment: .leading)
                // Keyed by channel only. Rows are keyed by person, so roster
                // updates diff in place; a key derived from the rows rebuilds
                // the whole list on every heartbeat and resets its stable
                // ordering.
                .id(activeChannelID)
            }
            .accessibilityIdentifier("bitchat.peers.list")
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }

        Group {
            if isEmbedded {
                content
            } else {
                content.themedSheetBackground()
            }
        }
        .onChange(of: activeChannelID) { _, _ in
            searchQuery = ""
        }
        .sheet(isPresented: $showVerifySheet) {
            if let verificationModel = appEnvironmentModels.require("ContentPeopleListView.verifySheet")?.verificationModel {
                VerificationSheetView(isPresented: $showVerifySheet)
                    .environment(verificationModel)
            }
        }
    }
}

private extension ContentPeopleListView {
    var peopleSheetTitle: String {
        String(localized: "content.header.people", comment: "Title for the people list sheet")
    }

    var peopleSheetSubtitle: String? {
        if case .location(let channel) = locationChannelsModel.selectedChannel {
            let count = peerListModel.visibleGeohashPeerCount
            if count > 0 {
                return "#\(channel.geohash.lowercased()) · \(count)"
            }
            return "#\(channel.geohash.lowercased())"
        }
        let nearbyCount = peerListModel.reachableMeshPeerCount + bridgeService.bridgedPeerCount
        if nearbyCount > 0 {
            return "#mesh · \(nearbyCount)"
        }
        return "#mesh"
    }
}

/// Modal alert asking for explicit consent before sending one private media
/// file in a clear signed envelope to a legacy client.
///
/// Uses `.alert` (never `.confirmationDialog`): on regular-width displays such
/// as iPhone Duo's inner screen, UIKit presents `.confirmationDialog` as a
/// popover and omits `.cancel` buttons, so outside taps bypass the cancel
/// action. A modal `.alert` always presents explicit Cancel / Send buttons and
/// never deadlocks root presentations.
struct LegacyPrivateMediaConsentAlertModifier: ViewModifier {
    @Environment(ConversationUIModel.self) private var conversationUIModel
    let isActive: Bool

    func body(content: Content) -> some View {
        let request = conversationUIModel.legacyPrivateMediaConsentRequest
        content.alert(
            String(
                localized: "content.private_media.legacy_warning.title",
                defaultValue: "Send without end-to-end encryption?",
                comment: "Title warning before sending private media to an older client in a clear signed envelope"
            ),
            isPresented: Binding(
                get: { isActive && request != nil },
                set: { presented in
                    if !presented, isActive, let requestID = request?.id {
                        Task { @MainActor in
                            conversationUIModel.resolveLegacyPrivateMediaConsent(
                                requestID: requestID,
                                approved: false
                            )
                        }
                    }
                }
            ),
            presenting: request
        ) { req in
            Button(
                String(
                    localized: "content.private_media.legacy_warning.send",
                    defaultValue: "send visible file",
                    comment: "Destructive confirmation action for one legacy clear private-media send"
                ),
                role: .destructive
            ) {
                conversationUIModel.resolveLegacyPrivateMediaConsent(
                    requestID: req.id,
                    approved: true
                )
            }
            Button(String(localized: "common.cancel"), role: .cancel) {
                conversationUIModel.resolveLegacyPrivateMediaConsent(
                    requestID: req.id,
                    approved: false
                )
            }
        } message: { req in
            Text(
                String(
                    format: String(
                        localized: "content.private_media.legacy_warning.message",
                        defaultValue: "%@'s client does not advertise encrypted private media. This file will be signed but not end-to-end encrypted, so mesh relays can see it. Send this file anyway?",
                        comment: "Warning explaining the confidentiality loss for one legacy private-media send; parameter is the peer name"
                    ),
                    locale: .current,
                    req.peerName
                )
            )
        }
    }
}

/// Presents the share-extension review alert from whichever modal boundary is
/// currently active (root view or the presented people/DM sheet), so returning
/// from an external Share Sheet while a DM is open never collides with the root
/// `.sheet` presenter or silently drops the active conversation.
struct SharedContentImportAlertModifier: ViewModifier {
    @Environment(SharedContentImportModel.self) private var sharedContentImportModel
    let isActive: Bool
    let destination: SharedContentDestination
    let onConfirm: (String) -> Void

    func body(content: Content) -> some View {
        let offer = sharedContentImportModel.offer
        content.alert(
            String(
                localized: "share_import.review.title",
                comment: "Title for reviewing content received from the share extension"
            ),
            isPresented: Binding(
                get: { isActive && offer != nil },
                set: { isPresented in
                    guard !isPresented,
                          isActive,
                          let dismissedOfferID = offer?.id,
                          sharedContentImportModel.offer?.id == dismissedOfferID else {
                        return
                    }
                    // Defer cancellation one hop so SwiftUI scene/modal
                    // reconciliation never mutates `@Observable` synchronously
                    // during a view update.
                    Task { @MainActor in
                        if sharedContentImportModel.offer?.id == dismissedOfferID {
                            sharedContentImportModel.cancel(destination: destination)
                        }
                    }
                }
            ),
            presenting: offer
        ) { _ in
            Button(String(localized: "common.cancel"), role: .cancel) {
                sharedContentImportModel.cancel(destination: destination)
            }
            Button(String(localized: "share_import.review.use_in_composer")) {
                guard let importedText = sharedContentImportModel.confirm(
                    destination: destination
                ) else { return }
                onConfirm(importedText)
            }
        } message: { offer in
            let format = String(
                localized: "share_import.review.message",
                comment: "Explains that shared content will replace the named destination's composer and will not be sent automatically"
            )
            let header = String(format: format, offer.destination.displayName)
            Text(verbatim: "\(header)\n\n\(offer.payload.preview)")
        }
    }
}
