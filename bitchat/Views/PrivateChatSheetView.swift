import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ContentPrivateChatSheetView: View {
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(PrivateInboxModel.self) private var privateInboxModel
    @Environment(PeerListModel.self) private var peerListModel
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(AppChromeModel.self) private var appChromeModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.contentFlexLayout) private var flexLayout

    private var pttPreferences: PTTPreferences { viewServices.pttPreferences }

    @Binding var showSidebar: Bool
    let draftModel: ComposerDraftModel
    @Binding var windowCountPrivate: [PeerID: Int]
    @Binding var isAtBottomPrivate: Bool
    var isTextFieldFocused: FocusState<Bool>.Binding
    var voiceRecordingVM: VoiceRecordingViewModel
    @Binding var showWalkieTalkieSheet: Bool
    @ThemedPalette private var palette
    @State private var showGroupInfoSheet = false
    @State private var showCrewRadarSheet = false
    @State private var showChessSheet = false
    @State private var pendingOpenWalkieTalkieAfterCrewRadar = false
    @State private var isSearchPresented = false
    @State private var searchQuery = ""
    @State private var privateSearchMatches: [String] = []
    @State private var searchMatchIndex: Int? = nil
    @State private var searchJumpNonce = 0
    @State private var searchTask: Task<Void, Never>?
    /// Set by a query change and kept until a search task runs, so a
    /// timeline refresh that replaces that task still jumps to the newest match.
    @State private var searchPendingJump = false

    let headerHeight: CGFloat
    let onSendMessage: () -> Void
    @Binding var mediaPickerMode: MediaPickerMode?
    /// True when hosted inline in the trailing pane of iPhone Duo's book split
    /// layout (matches adjacent floating top bar height and skips sheet chrome).
    var isInline: Bool = false

    /// Inline panes share `ContentView`'s root `$showWalkieTalkieSheet` binding
    /// and must not attach a second `.sheet` presenter to the same binding.
    static func shouldAttachWalkieTalkieSheet(isInline: Bool) -> Bool {
        !isInline
    }

    private var activePrivateSearchMessageID: String? {
        guard isSearchPresented,
              let idx = searchMatchIndex,
              privateSearchMatches.indices.contains(idx) else { return nil }
        return privateSearchMatches[idx]
    }

    private func schedulePrivateSearch(for query: String, jumpToLatest: Bool = true) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSearchPresented, !trimmed.isEmpty, let peer = privateConversationModel.selectedPeerID else {
            privateSearchMatches = []
            searchMatchIndex = nil
            searchPendingJump = false
            return
        }
        if jumpToLatest {
            searchPendingJump = true
        }
        let previousActiveID = activePrivateSearchMessageID
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, isSearchPresented else { return }
            let shouldJump = searchPendingJump
            searchPendingJump = false
            let latest = MessageInteractionCodec.matchingMessageIDs(
                in: privateInboxModel.messages(for: peer),
                query: query
            )
            privateSearchMatches = latest
            if latest.isEmpty {
                searchMatchIndex = nil
            } else if shouldJump {
                searchMatchIndex = latest.count - 1
                searchJumpNonce &+= 1
            } else if let previousActiveID, let keptIndex = latest.firstIndex(of: previousActiveID) {
                searchMatchIndex = keptIndex
            } else {
                searchMatchIndex = min(searchMatchIndex ?? (latest.count - 1), latest.count - 1)
            }
        }
    }

    var body: some View {
        let content = Group {
            if let flex = flexLayout, !isInline {
                // Flex / Tabletop posture: header + readable timeline above
                // the crease; composer + transport caption flat below.
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        privateHeaderBar
                        privateConnectivityBanner
                        privateSearchBar
                        privateTimelineList
                    }
                    .frame(height: flex.topHeight)

                    ContentRowGap(height: flex.gapHeight)

                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        privacyCaption
                        privateComposer
                    }
                    .frame(height: flex.bottomHeight)
                }
            } else {
                VStack(spacing: 0) {
                    privateHeaderBar
                    privateConnectivityBanner
                    privateSearchBar
                    privateTimelineList
                    privacyCaption
                    privateComposer
                }
            }
        }

        Group {
            if isInline {
                content
            } else {
                content.themedSheetBackground()
            }
        }
        .foregroundColor(palette.primary)
        .sheet(isPresented: $showGroupInfoSheet) {
            if let peerID = privateConversationModel.selectedPeerID, peerID.isGroup {
                GroupInfoSheet(groupPeerID: peerID)
                    .environment(privateConversationModel)
                    .environment(peerListModel)
            }
        }
        .sheet(
            isPresented: $showCrewRadarSheet,
            onDismiss: {
                if pendingOpenWalkieTalkieAfterCrewRadar {
                    pendingOpenWalkieTalkieAfterCrewRadar = false
                    showWalkieTalkieSheet = true
                }
            }
        ) {
            if let peerID = privateConversationModel.selectedPeerID,
               peerID.isGroup,
               let group = privateConversationModel.group(for: peerID) {
                let services = appEnvironmentModels?.viewServices ?? .live
                CrewRadarSheetView(
                    group: group,
                    crewInviteURL: privateConversationModel.crewInviteURL(for: group),
                    radarStore: services.crewRadarStore,
                    locationManager: services.locationStateManager,
                    triBandRadio: services.triBandRadioCoordinator,
                    onSendLocationBeacon: { beacon in
                        privateConversationModel.sendCrewLocationBeacon(beacon, to: peerID)
                    },
                    onSendCheckIn: { status, beacon in
                        privateConversationModel.sendCrewCheckIn(status, location: beacon, to: peerID)
                    },
                    onOpenWalkieTalkie: {
                        pendingOpenWalkieTalkieAfterCrewRadar = true
                    }
                )
            }
        }
        .sheet(isPresented: $showChessSheet) {
            if let headerState = privateConversationModel.selectedHeaderState,
               !headerState.isGroupConversation {
                ChessSheetView(
                    peerKey: headerState.conversationPeerID.id,
                    opponentName: headerState.displayName,
                    localNickname: privateConversationModel.localNickname
                )
            }
        }
        .modifier(
            PrivateChatWalkieTalkieSheetModifier(
                isInline: isInline,
                isPresented: $showWalkieTalkieSheet,
                voiceRecordingVM: voiceRecordingVM
            )
        )
        .onChange(of: privateConversationModel.selectedPeerID) {
            pendingOpenWalkieTalkieAfterCrewRadar = false
            searchTask?.cancel()
            searchTask = nil
            privateSearchMatches = []
            isSearchPresented = false
            searchQuery = ""
            searchMatchIndex = nil
            searchPendingJump = false
        }
        .onDisappear {
            pendingOpenWalkieTalkieAfterCrewRadar = false
            searchTask?.cancel()
            searchTask = nil
        }
        #if os(macOS)
        .onExitCommand {
            if isSearchPresented {
                searchTask?.cancel()
                searchTask = nil
                isSearchPresented = false
                searchQuery = ""
                privateSearchMatches = []
                searchMatchIndex = nil
                searchPendingJump = false
            } else {
                withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                    privateConversationModel.endConversation()
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private var privateHeaderBar: some View {
        if let headerState = privateConversationModel.selectedHeaderState {
            AppTopBar(style: isInline ? .floating : .sheet) {
                HStack(spacing: 6) {
                    Button(action: {
                        withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                            privateConversationModel.endConversation()
                        }
                    }) {
                        Image(systemName: "chevron.left")
                            .font(.bitchatSystem(size: ChromeMetrics.backChevronSize, weight: .semibold))
                            .flipsForRightToLeftLayoutDirection(true)
                            .foregroundColor(palette.primary)
                            .frame(minWidth: 36, minHeight: ChromeMetrics.iconTapSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        String(localized: "content.accessibility.back_to_main_chat", comment: "Accessibility label for returning to main chat")
                    )

                    ContentPrivateHeaderInfoButton(
                        headerState: headerState,
                        headerHeight: headerHeight,
                        onShowGroupInfo: { showGroupInfoSheet = true }
                    )
                }
            } trailing: {
                if headerState.isGroupConversation {
                    TopBarIconButton(
                        systemImage: "location.north.line.fill",
                        accessibilityLabel: String(localized: "crew.radar.title", defaultValue: "Crew Radar", comment: "Title of the Offline Crew Mode radar sheet"),
                        color: palette.accent,
                        action: {
                            isTextFieldFocused.wrappedValue = false
                            showCrewRadarSheet = true
                        }
                    )
                }

                if !headerState.isGroupConversation {
                    let hasChessInvite = ChessSessionManager.shared.pendingInviteCount(forPeer: headerState.conversationPeerID.id) > 0
                    TopBarIconButton(
                        systemImage: "crown.fill",
                        accessibilityLabel: "Play Chess",
                        color: hasChessInvite ? ChessTheme.primaryGreen : palette.secondary,
                        action: {
                            isTextFieldFocused.wrappedValue = false
                            ChessSessionManager.shared.onSendWireMessage = { payload, targetPeerKey in
                                privateConversationModel.sendPrivateMessage(payload, to: PeerID(str: targetPeerKey))
                            }
                            showChessSheet = true
                        }
                    )
                }

                if !headerState.conversationPeerID.isGeoDM {
                    let someoneSpeaking = conversationUIModel.activeTalkerInCurrentContext(
                        selectedPeerID: headerState.conversationPeerID
                    ) != nil
                    TopBarIconButton(
                        systemImage: "radio",
                        accessibilityLabel: String(localized: "walkie.accessibility.open", defaultValue: "Open walkie-talkie", comment: "Accessibility label for the header walkie-talkie button"),
                        color: someoneSpeaking ? Color.red : (pttPreferences.liveVoiceEnabled ? palette.accent : palette.secondary),
                        action: {
                            isTextFieldFocused.wrappedValue = false
                            showWalkieTalkieSheet = true
                        }
                    )
                    .modifier(PulsingOpacityModifier(active: someoneSpeaking))
                }

                TopBarIconButton(
                    systemImage: "magnifyingglass",
                    accessibilityLabel: String(localized: "chat.search.accessibility", defaultValue: "Search in chat", comment: "Accessibility label for in-chat search toggle button"),
                    color: isSearchPresented ? palette.accent : palette.secondary,
                    action: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isSearchPresented.toggle()
                            if !isSearchPresented {
                                searchTask?.cancel()
                                searchQuery = ""
                                privateSearchMatches = []
                                searchMatchIndex = nil
                                searchPendingJump = false
                            }
                        }
                    }
                )

                let activeTimer = privateConversationModel.disappearingTimer(for: headerState.conversationPeerID)
                Menu {
                    ForEach(DisappearingTimer.allCases) { option in
                        Button {
                            privateConversationModel.setDisappearingTimer(
                                option,
                                for: headerState.conversationPeerID
                            )
                        } label: {
                            HStack {
                                Text(option.displayName)
                                if activeTimer == option {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: activeTimer.iconName)
                        .font(.bitchatSystem(size: ChromeMetrics.iconSize, weight: .medium))
                        .foregroundColor(activeTimer == .off ? palette.secondary : Color.orange)
                        .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel(
                    String(localized: "chat.timer.label", defaultValue: "Disappearing messages", comment: "Accessibility label for disappearing messages menu")
                )
                .accessibilityValue(activeTimer.displayName)
            }
        }
    }

    private var privateConnectivityBanner: some View {
        let torIssue: ConnectivityIssue? = {
            guard let availability = privateConversationModel.selectedHeaderState?.availability,
                  availability == .nostrQueued || availability == .nostrAvailable else {
                return nil
            }
            return ConnectivityIssue.resolveTorOnly(
                torBlocked: appChromeModel.torBlocked,
                torTransientStatus: appChromeModel.torTransientStatus
            )
        }()
        return VStack(spacing: 0) {
            if let torIssue {
                ConnectivityStatusBanner(issue: torIssue)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds), value: torIssue)
    }

    @ViewBuilder
    private var privateSearchBar: some View {
        if isSearchPresented {
            let matches = privateSearchMatches
            let peerMessages = privateConversationModel.selectedPeerID.map { privateInboxModel.messages(for: $0) } ?? []
            let timelineToken = "\(privateConversationModel.selectedPeerID?.id ?? "")|\(peerMessages.count)|\(peerMessages.first?.id ?? "")|\(peerMessages.last?.id ?? "")|\(peerMessages.last?.content.utf8.count ?? 0)"
            ChatSearchBar(
                query: $searchQuery,
                matchCount: matches.count,
                activeMatchIndex: searchMatchIndex,
                onPrevious: {
                    guard !matches.isEmpty else { return }
                    if let current = searchMatchIndex {
                        searchMatchIndex = (current - 1 + matches.count) % matches.count
                    } else {
                        searchMatchIndex = matches.count - 1
                    }
                    searchJumpNonce &+= 1
                },
                onNext: {
                    guard !matches.isEmpty else { return }
                    if let current = searchMatchIndex {
                        searchMatchIndex = (current + 1) % matches.count
                    } else {
                        searchMatchIndex = 0
                    }
                    searchJumpNonce &+= 1
                },
                onClose: {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        searchTask?.cancel()
                        isSearchPresented = false
                        searchQuery = ""
                        privateSearchMatches = []
                        searchMatchIndex = nil
                        searchPendingJump = false
                    }
                }
            )
            .onChange(of: searchQuery) { _, newQuery in
                schedulePrivateSearch(for: newQuery, jumpToLatest: true)
            }
            .onChange(of: timelineToken) { _, _ in
                schedulePrivateSearch(for: searchQuery, jumpToLatest: false)
            }
        }
    }

    @ViewBuilder
    private var privateTimelineList: some View {
        let list = PrivateMessageListView(
            privatePeer: privateConversationModel.selectedPeerID,
            isAtBottom: $isAtBottomPrivate,
            windowCountPrivate: $windowCountPrivate,
            showSidebar: $showSidebar,
            isTextFieldFocused: isTextFieldFocused,
            highlightedMessageID: activePrivateSearchMessageID,
            jumpRequestID: searchJumpNonce
        )
        .themedSurface()
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        if isInline {
            list
        } else {
            // Leading-edge-only swipe-right-to-leave: unlike a SwiftUI
            // highPriorityGesture(DragGesture), this UIKit recognizer rejects
            // non-edge and vertical drags in `gestureRecognizerShouldBegin`, so
            // it never cancels `ScrollView`'s pan gesture or blocks scrolling.
            #if os(iOS)
            list.background(
                LeadingEdgeSwipeToLeaveBridge {
                    withAnimation(.easeInOut(duration: TransportConfig.uiAnimationMediumSeconds)) {
                        privateConversationModel.endConversation()
                    }
                }
            )
            #else
            list
            #endif
        }
    }

    private var privateComposer: some View {
        ContentComposerView(
            draftModel: draftModel,
            isTextFieldFocused: isTextFieldFocused,
            voiceRecordingVM: voiceRecordingVM,
            onSendMessage: onSendMessage,
            mediaPickerMode: $mediaPickerMode
        )
    }

    /// Persistent one-line indicator above the private composer showing both
    /// encryption posture and how the next message will move (Bluetooth mesh,
    /// Nostr relay, hybrid group split, or queued offline for reconnect/courier).
    private var privacyCaption: some View {
        let info = transportCaptionInfo
        return HStack(spacing: 5) {
            Image(systemName: info.icon)
                .font(.bitchatSystem(size: 10, weight: .medium))
                .foregroundColor(info.tint)
                .offset(y: info.icon == "lock.fill" ? -0.5 : 0)
            Text(verbatim: info.text)
                .bitchatFont(size: 11, weight: .medium)
                .foregroundColor(palette.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .themedSurface()
        .accessibilityElement(children: .combine)
    }

    private var transportCaptionInfo: (icon: String, tint: Color, text: String) {
        guard let header = privateConversationModel.selectedHeaderState else {
            return (
                "lock.fill",
                Color.orange.opacity(0.85),
                String(localized: "content.private.caption", comment: "Caption above the private chat composer before encryption is established")
            )
        }

        if header.isGroupConversation {
            let mesh = header.groupMeshReachableCount
            let nostr = header.groupNostrReachableCount
            let nostrQueued = header.groupNostrQueuedCount
            if mesh > 0 && nostr > 0 {
                return (
                    "lock.fill",
                    palette.accent,
                    String(
                        format: String(localized: "content.private.transport.group_hybrid", defaultValue: "Encrypted · %lld on mesh, %lld via Nostr", comment: "Group transport caption when members span Bluetooth mesh and Nostr"),
                        locale: .current,
                        mesh,
                        nostr
                    )
                )
            } else if mesh > 0 {
                return (
                    "antenna.radiowaves.left.and.right",
                    palette.accentBlue,
                    String(
                        format: String(localized: "content.private.transport.group_mesh", defaultValue: "Encrypted · %lld on Bluetooth mesh", comment: "Group transport caption when members are reachable over Bluetooth mesh"),
                        locale: .current,
                        mesh
                    )
                )
            } else if nostr > 0 {
                return (
                    "globe",
                    .purple,
                    String(
                        format: String(localized: "content.private.transport.group_nostr", defaultValue: "Encrypted · %lld via Nostr relay", comment: "Group transport caption when members are reachable via Nostr"),
                        locale: .current,
                        nostr
                    )
                )
            } else if nostrQueued > 0 {
                return (
                    "clock.arrow.circlepath",
                    .purple.opacity(0.85),
                    String(localized: "content.private.transport.group_nostr_queued", defaultValue: "Encrypted · Queued for Nostr relay", comment: "Group transport caption when members have Nostr keys and messages will flush once a Nostr relay connects")
                )
            } else if header.groupOtherMemberCount > 0 {
                return (
                    "clock.arrow.circlepath",
                    Color.orange.opacity(0.9),
                    String(localized: "content.private.transport.group_offline", defaultValue: "Encrypted · Members offline, sends on reconnect", comment: "Group transport caption when all other members are offline")
                )
            }
            return (
                "lock.fill",
                Color.orange.opacity(0.85),
                String(localized: "content.private.caption_group", comment: "Caption above the group chat composer noting messages are encrypted to group members")
            )
        }

        let isGeoDM = header.conversationPeerID.isGeoDM
        let noiseSecured: Bool = {
            switch header.encryptionStatus {
            case .noiseSecured, .noiseVerified: return true
            default: return false
            }
        }()

        switch header.availability {
        case .bluetoothConnected:
            let text = noiseSecured
                ? String(localized: "content.private.transport.ble_encrypted", defaultValue: "Encrypted · Direct Bluetooth", comment: "DM transport caption for secured direct Bluetooth connection")
                : String(localized: "content.private.transport.ble_securing", defaultValue: "Direct Bluetooth · Securing session", comment: "DM transport caption while Bluetooth Noise handshake is pending")
            return ("dot.radiowaves.left.and.right", palette.accentBlue, text)

        case .meshReachable:
            let text = noiseSecured
                ? String(localized: "content.private.transport.mesh_encrypted", defaultValue: "Encrypted · Relayed on mesh", comment: "DM transport caption for secured multi-hop mesh path")
                : String(localized: "content.private.transport.mesh_securing", defaultValue: "Mesh relay · Securing session", comment: "DM transport caption while multi-hop mesh Noise handshake is pending")
            return ("point.3.filled.connected.trianglepath.dotted", palette.accentBlue, text)

        case .nostrAvailable:
            let text = isGeoDM
                ? String(localized: "content.private.transport.nostr_geo", defaultValue: "Encrypted · Nostr location DM", comment: "DM transport caption for a geohash Nostr DM")
                : String(localized: "content.private.transport.nostr_relay", defaultValue: "Encrypted · Nostr relay", comment: "DM transport caption for a Nostr-routed DM")
            return ("globe", .purple, text)

        case .nostrQueued:
            return (
                "clock.arrow.circlepath",
                .purple.opacity(0.85),
                String(localized: "content.private.transport.group_nostr_queued", defaultValue: "Encrypted · Queued for Nostr relay", comment: "Group transport caption when members have Nostr keys and messages will flush once a Nostr relay connects")
            )

        case .offline:
            return (
                "clock.arrow.circlepath",
                Color.orange.opacity(0.9),
                String(localized: "content.private.transport.offline_queue", defaultValue: "Offline · Messages queue until reconnect or courier", comment: "DM transport caption when peer is currently offline")
            )
        }
    }
}

private struct PrivateChatWalkieTalkieSheetModifier: ViewModifier {
    let isInline: Bool
    @Binding var isPresented: Bool
    let voiceRecordingVM: VoiceRecordingViewModel
    @Environment(\.appEnvironmentModels) private var appEnvironmentModels

    @ViewBuilder
    func body(content: Content) -> some View {
        if ContentPrivateChatSheetView.shouldAttachWalkieTalkieSheet(isInline: isInline) {
            content.sheet(isPresented: $isPresented) {
                if let models = appEnvironmentModels.require("ContentPrivateChatSheetView.walkieTalkieSheet") {
                    WalkieTalkieSheetView(
                        voiceRecordingVM: voiceRecordingVM,
                        allowsChannelSwitching: false,
                        services: models.viewServices
                    )
                    .installAppEnvironment(models)
                    #if os(iOS)
                    .presentationDetents(WalkieTalkieSheetView.iOSPresentationDetents)
                    .presentationDragIndicator(.visible)
                    #endif
                }
            }
        } else {
            content
        }
    }
}

private struct ContentPrivateHeaderInfoButton: View {
    @Environment(AppChromeModel.self) private var appChromeModel
    @ThemedPalette private var palette

    let headerState: PrivateConversationHeaderState
    let headerHeight: CGFloat
    var onShowGroupInfo: () -> Void = {}

    var body: some View {
        Button(action: {
            if headerState.isGroupConversation {
                onShowGroupInfo()
                return
            }
            appChromeModel.showFingerprint(for: headerState.headerPeerID)
        }) {
            HStack(spacing: 6) {
                if headerState.isGroupConversation {
                    Image(systemName: "person.3.fill")
                        .font(.bitchatSystem(size: 14, weight: .medium))
                        .foregroundColor(palette.primary)
                        .accessibilityLabel(String(localized: "content.accessibility.group_chat", comment: "Accessibility label for the group chat indicator"))
                } else {
                    switch headerState.availability {
                    case .bluetoothConnected:
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.bitchatSystem(size: 14, weight: .medium))
                            .foregroundColor(palette.primary)
                            .accessibilityLabel(String(localized: "content.accessibility.connected_mesh", comment: "Accessibility label for mesh-connected peer indicator"))
                    case .meshReachable:
                        Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                            .font(.bitchatSystem(size: 14, weight: .medium))
                            .foregroundColor(palette.primary)
                            .accessibilityLabel(String(localized: "content.accessibility.reachable_mesh", comment: "Accessibility label for mesh-reachable peer indicator"))
                    case .nostrAvailable:
                        Image(systemName: "globe")
                            .font(.bitchatSystem(size: 14, weight: .medium))
                            .foregroundColor(.purple)
                            .accessibilityLabel(String(localized: "content.accessibility.available_nostr", comment: "Accessibility label for Nostr-available peer indicator"))
                    case .nostrQueued:
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.bitchatSystem(size: 14, weight: .medium))
                            .foregroundColor(.purple.opacity(0.85))
                            .accessibilityLabel(String(localized: "content.private.transport.group_nostr_queued", defaultValue: "Encrypted · Queued for Nostr relay", comment: "Group transport caption when members have Nostr keys and messages will flush once a Nostr relay connects"))
                    case .offline:
                        Image(systemName: "antenna.radiowaves.left.and.right.slash")
                            .font(.bitchatSystem(size: 14, weight: .medium))
                            .foregroundColor(palette.secondary)
                            .accessibilityLabel(String(localized: "mesh_peers.state.offline", comment: "State label for a peer that is not currently reachable"))
                    }
                }

                Text(headerState.displayName)
                    .bitchatFont(size: 17, weight: .bold)
                    .foregroundColor(palette.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let encryptionStatus = headerState.encryptionStatus,
                   let icon = encryptionStatus.icon {
                    Image(systemName: icon)
                        .font(.bitchatSystem(size: 13, weight: .medium))
                        .offset(y: icon.hasPrefix("lock") ? -0.5 : 0)
                        .foregroundColor(
                            encryptionStatus == .noiseVerified || encryptionStatus == .noiseSecured
                            ? palette.secondary
                            : palette.alertRed
                        )
                        .accessibilityLabel(
                            String(
                                format: String(localized: "content.accessibility.encryption_status", comment: "Accessibility label announcing encryption status"),
                                locale: .current,
                                encryptionStatus.accessibilityDescription
                            )
                        )
                } else if !headerState.isGroupConversation && headerState.isVerified {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.bitchatSystem(size: 13, weight: .medium))
                        .foregroundColor(palette.secondary)
                        .accessibilityLabel(
                            String(
                                format: String(localized: "content.accessibility.encryption_status", comment: "Accessibility label announcing encryption status"),
                                locale: .current,
                                EncryptionStatus.noiseVerified.accessibilityDescription
                            )
                        )
                } else if headerState.isGroupConversation {
                    Image(systemName: "lock.fill")
                        .font(.bitchatSystem(size: 13, weight: .medium))
                        .offset(y: -0.5)
                        .foregroundColor(palette.secondary)
                        .accessibilityLabel(
                            String(
                                format: String(localized: "content.accessibility.encryption_status", comment: "Accessibility label announcing encryption status"),
                                locale: .current,
                                EncryptionStatus.noiseSecured.accessibilityDescription
                            )
                        )
                }

            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(headerAccessibilityLabel)
        .accessibilityHint(
            headerState.isGroupConversation
            ? String(localized: "content.accessibility.group_info_hint", defaultValue: "Double-tap to view group info and members", comment: "Accessibility hint for opening group info sheet")
            : String(localized: "content.accessibility.view_fingerprint_hint", comment: "Accessibility hint for viewing encryption fingerprint")
        )
        .frame(minHeight: headerHeight)
    }

    private var headerAccessibilityLabel: String {
        var parts: [String] = []
        if headerState.isGroupConversation {
            parts.append(String(localized: "content.accessibility.group_chat", comment: "Accessibility label for the group chat indicator"))
            parts.append(headerState.displayName)
            parts.append(String(
                format: String(localized: "content.accessibility.encryption_status", comment: "Accessibility label announcing encryption status"),
                locale: .current,
                EncryptionStatus.noiseSecured.accessibilityDescription
            ))
        } else {
            parts.append(String(
                format: String(localized: "content.accessibility.private_chat_header", comment: "Accessibility label describing the private chat header"),
                locale: .current,
                headerState.displayName
            ))
            switch headerState.availability {
            case .bluetoothConnected:
                parts.append(String(localized: "content.accessibility.connected_mesh", comment: "Accessibility label for mesh-connected peer indicator"))
            case .meshReachable:
                parts.append(String(localized: "content.accessibility.reachable_mesh", comment: "Accessibility label for mesh-reachable peer indicator"))
            case .nostrAvailable:
                parts.append(String(localized: "content.accessibility.available_nostr", comment: "Accessibility label for Nostr-available peer indicator"))
            case .nostrQueued:
                parts.append(String(localized: "content.private.transport.group_nostr_queued", defaultValue: "Encrypted · Queued for Nostr relay", comment: "Group transport caption when members have Nostr keys and messages will flush once a Nostr relay connects"))
            case .offline:
                parts.append(String(localized: "mesh_peers.state.offline", comment: "State label for a peer that is not currently reachable"))
            }
            if let encryptionStatus = headerState.encryptionStatus {
                parts.append(String(
                    format: String(localized: "content.accessibility.encryption_status", comment: "Accessibility label announcing encryption status"),
                    locale: .current,
                    encryptionStatus.accessibilityDescription
                ))
            } else if headerState.isVerified {
                parts.append(String(
                    format: String(localized: "content.accessibility.encryption_status", comment: "Accessibility label announcing encryption status"),
                    locale: .current,
                    EncryptionStatus.noiseVerified.accessibilityDescription
                ))
            }
        }
        return parts.joined(separator: ", ")
    }
}

#if os(iOS)
/// Attaches a leading-edge horizontal `UIPanGestureRecognizer` to the enclosing
/// container view without interfering with vertical `ScrollView` scrolling or
/// child taps. `gestureRecognizerShouldBegin` rejects any touch outside the
/// timeline's leading 32pt edge or moving predominantly vertically before the
/// recognizer can enter `.began`, so `UIScrollView.panGestureRecognizer` is
/// never cancelled during normal scrolling.
private struct LeadingEdgeSwipeToLeaveBridge: UIViewRepresentable {
    let onLeave: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLeave: onLeave)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onMoveToSuperview = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.onLeave = onLeave
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onMoveToSuperview: ((UIView) -> Void)?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onMoveToSuperview?(self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onMoveToSuperview?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onLeave: () -> Void
        private weak var anchorView: UIView?
        private weak var attachedView: UIView?
        private var panRecognizer: UIPanGestureRecognizer?

        init(onLeave: @escaping () -> Void) {
            self.onLeave = onLeave
        }

        func attachIfNeeded(from anchor: UIView) {
            anchorView = anchor
            guard let host = anchor.superview else { return }
            guard host !== attachedView else { return }
            detach()

            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            host.addGestureRecognizer(recognizer)
            attachedView = host
            panRecognizer = recognizer
        }

        func detach() {
            if let recognizer = panRecognizer, let view = attachedView {
                view.removeGestureRecognizer(recognizer)
            }
            panRecognizer = nil
            attachedView = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let anchor = anchorView else {
                return false
            }
            let location = pan.location(in: anchor)
            guard anchor.bounds.contains(location) else { return false }
            let velocity = pan.velocity(in: anchor)
            let isRTL = anchor.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let edgeDistance = isRTL ? (anchor.bounds.width - location.x) : location.x
            let leadingVelocity = isRTL ? -velocity.x : velocity.x
            return edgeDistance <= 32
                && leadingVelocity > 0
                && leadingVelocity > abs(velocity.y) * 1.5
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, let anchor = anchorView else { return }
            let translation = pan.translation(in: anchor)
            let isRTL = anchor.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let horizontal = isRTL ? -translation.x : translation.x
            let vertical = abs(translation.y)
            guard horizontal > 80, vertical < 60 else { return }
            onLeave()
        }
    }
}
#endif
