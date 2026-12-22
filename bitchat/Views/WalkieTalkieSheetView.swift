//
// WalkieTalkieSheetView.swift
// bitchat
//
// Dedicated push-to-talk deck for Nearby (#mesh) and mesh-reachable DMs:
// big thumb-friendly hold-to-talk pad, live voice-level ring, slide-up
// hands-free lock, slide-left cancel, quick channel switcher, and 1-tap
// live/mute/chirp controls.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct WalkiePadGestureTracker: Equatable, Sendable {
    enum CancellationAction: Equatable, Sendable {
        case none
        case cancelActiveHold
    }

    private(set) var pressStartedHold = false
    private(set) var pressFinishedNormally = false
    private(set) var lockedDuringCurrentPress = false
    private(set) var hasEvaluatedCurrentTouch = false

    mutating func beginHold() {
        hasEvaluatedCurrentTouch = true
        pressStartedHold = true
        pressFinishedNormally = false
        lockedDuringCurrentPress = false
    }

    mutating func evaluateTouchStart(canStartHold: Bool) -> Bool {
        hasEvaluatedCurrentTouch = true
        guard canStartHold else { return false }
        beginHold()
        return true
    }

    mutating func markLockedDuringHold() {
        lockedDuringCurrentPress = true
        pressStartedHold = false
    }

    /// Marks normal touch-up (`DragGesture.onEnded`). Returns `true` when this
    /// release concludes the same drag that just locked recording so the caller
    /// keeps the locked recording active instead of immediately stopping it.
    mutating func endNormally() -> Bool {
        hasEvaluatedCurrentTouch = false
        pressFinishedNormally = true
        pressStartedHold = false
        if lockedDuringCurrentPress {
            lockedDuringCurrentPress = false
            return true
        }
        return false
    }

    mutating func handleGestureStateChanged(
        isPressed: Bool,
        isLockedRecording: Bool
    ) -> CancellationAction {
        guard !isPressed else { return .none }
        defer {
            hasEvaluatedCurrentTouch = false
            pressFinishedNormally = false
            lockedDuringCurrentPress = false
        }
        if !pressFinishedNormally && pressStartedHold && !isLockedRecording {
            pressStartedHold = false
            return .cancelActiveHold
        }
        return .none
    }

    mutating func reset() {
        hasEvaluatedCurrentTouch = false
        pressStartedHold = false
        pressFinishedNormally = false
        lockedDuringCurrentPress = false
    }
}

enum WalkieTalkieOwner: Hashable, Sendable {
    case pad
}

enum WalkiePadSecondaryControl: Equatable, Sendable {
    case lockedCancel
    case activeGestureHint
    case foreignActiveHidden
    case briefHint(String)
    case idleHint
}

struct WalkieTalkieSheetView: View {
    @Environment(ConversationUIModel.self) private var conversationUIModel
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(PeerListModel.self) private var peerListModel
    var voiceRecordingVM: VoiceRecordingViewModel
    private let pttPreferences: PTTPreferences
    #if os(iOS)
    private let systemPTT: SystemPTTChannelManager
    #endif
    @Environment(\.dismiss) private var dismiss
    @Environment(\.contentFlexLayout) private var flexLayout
    @Environment(\.layoutDirection) private var layoutDirection
    @ThemedPalette private var palette

    @State private var isSlideCanceling = false
    @State private var isApproachingLock = false
    @State private var padDragOffset: CGSize = .zero
    @State private var padGestureTracker = WalkiePadGestureTracker()
    @GestureState private var isPadPressed = false
    @State private var activePadHoldGeneration: UInt64?

    @MainActor
    static func handlePadDisappear(
        voiceRecordingVM: VoiceRecordingViewModel,
        activePadHoldGeneration: inout UInt64?
    ) {
        if let generation = activePadHoldGeneration, !voiceRecordingVM.isLockedRecording {
            voiceRecordingVM.controlRemoved(
                owner: WalkieTalkieOwner.pad,
                expectedGeneration: generation
            )
        }
        activePadHoldGeneration = nil
    }

    @MainActor
    private static func matchesActiveTarget(
        _ voiceRecordingVM: VoiceRecordingViewModel,
        currentTarget: VoiceNoteTarget?
    ) -> Bool {
        guard let currentTarget, let captured = voiceRecordingVM.capturedTarget else {
            return true
        }
        return captured == currentTarget
    }

    @MainActor
    private static func ownsPadGeneration(
        _ ownedPadHoldGeneration: UInt64?,
        in voiceRecordingVM: VoiceRecordingViewModel
    ) -> Bool {
        guard let ownedPadHoldGeneration else { return false }
        return voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
            && voiceRecordingVM.holdGeneration == ownedPadHoldGeneration
    }

    @MainActor
    private static func matchesOrOwnsActivePadTarget(
        _ voiceRecordingVM: VoiceRecordingViewModel,
        currentTarget: VoiceNoteTarget?,
        ownedPadHoldGeneration: UInt64? = nil
    ) -> Bool {
        if ownsPadGeneration(ownedPadHoldGeneration, in: voiceRecordingVM) {
            return true
        }
        return matchesActiveTarget(voiceRecordingVM, currentTarget: currentTarget)
    }

    @MainActor
    private static func pressOwnsUnlockedPadHold(
        in voiceRecordingVM: VoiceRecordingViewModel,
        startedByPress: Bool,
        expectedGeneration: UInt64?
    ) -> Bool {
        guard !voiceRecordingVM.isLockedRecording,
              voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) else {
            return false
        }
        if let expectedGeneration {
            return voiceRecordingVM.holdGeneration == expectedGeneration
        }
        return startedByPress
    }

    @MainActor
    static func secondaryControl(
        for voiceRecordingVM: VoiceRecordingViewModel,
        currentTarget: VoiceNoteTarget? = nil,
        ownedPadHoldGeneration: UInt64? = nil
    ) -> WalkiePadSecondaryControl {
        let matchesTarget = matchesOrOwnsActivePadTarget(
            voiceRecordingVM,
            currentTarget: currentTarget,
            ownedPadHoldGeneration: ownedPadHoldGeneration
        )
        if matchesTarget && voiceRecordingVM.isLockedRecording && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
            return .lockedCancel
        }
        if voiceRecordingVM.state.isActive {
            return (matchesTarget && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad))
                ? .activeGestureHint
                : .foreignActiveHidden
        }
        if let hint = voiceRecordingVM.briefHint {
            return .briefHint(hint)
        }
        return .idleHint
    }

    @MainActor
    static func canSwitchChannel(
        for voiceRecordingVM: VoiceRecordingViewModel,
        allowsChannelSwitching: Bool
    ) -> Bool {
        allowsChannelSwitching && voiceRecordingVM.state == .idle && voiceRecordingVM.holdOwner == nil
    }

    @MainActor
    static func isLockedPadHoldInTarget(
        for voiceRecordingVM: VoiceRecordingViewModel,
        currentTarget: VoiceNoteTarget,
        ownedPadHoldGeneration: UInt64? = nil
    ) -> Bool {
        voiceRecordingVM.isLockedRecording
            && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
            && matchesOrOwnsActivePadTarget(
                voiceRecordingVM,
                currentTarget: currentTarget,
                ownedPadHoldGeneration: ownedPadHoldGeneration
            )
    }

    @MainActor
    static func isPadShowingActiveTransmission(
        for voiceRecordingVM: VoiceRecordingViewModel,
        currentTarget: VoiceNoteTarget,
        ownedPadHoldGeneration: UInt64? = nil
    ) -> Bool {
        guard voiceRecordingVM.state.isActive else {
            return false
        }
        if ownsPadGeneration(ownedPadHoldGeneration, in: voiceRecordingVM) {
            return true
        }
        guard matchesActiveTarget(voiceRecordingVM, currentTarget: currentTarget) else {
            return false
        }
        return voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
            || voiceRecordingVM.isOwned(by: ContentView.SystemPTTOwner.channel)
    }

    @MainActor
    static func handlePadDragChanged(
        translation: CGSize,
        layoutDirection: LayoutDirection,
        canTalk: Bool,
        currentTarget: VoiceNoteTarget,
        voiceRecordingVM: VoiceRecordingViewModel,
        tracker: inout WalkiePadGestureTracker,
        activePadHoldGeneration: inout UInt64?,
        padDragOffset: inout CGSize,
        isSlideCanceling: inout Bool,
        isApproachingLock: inout Bool
    ) {
        let alreadyOwnsPress = pressOwnsUnlockedPadHold(
            in: voiceRecordingVM,
            startedByPress: tracker.pressStartedHold,
            expectedGeneration: activePadHoldGeneration
        )
        guard canTalk || alreadyOwnsPress else { return }
        if !alreadyOwnsPress,
           isLockedPadHoldInTarget(
               for: voiceRecordingVM,
               currentTarget: currentTarget,
               ownedPadHoldGeneration: activePadHoldGeneration
           ) {
            return
        }
        if !tracker.hasEvaluatedCurrentTouch {
            let canStart = canTalk && voiceRecordingVM.state == .idle && voiceRecordingVM.holdOwner == nil
            if tracker.evaluateTouchStart(canStartHold: canStart) {
                voiceRecordingVM.start(
                    shouldShow: true,
                    target: currentTarget,
                    owner: WalkieTalkieOwner.pad
                )
                activePadHoldGeneration = voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
                    ? voiceRecordingVM.holdGeneration
                    : nil
            }
        }
        if pressOwnsUnlockedPadHold(
            in: voiceRecordingVM,
            startedByPress: tracker.pressStartedHold,
            expectedGeneration: activePadHoldGeneration
        ),
           voiceRecordingVM.state.isActive {
            padDragOffset = translation
            let cancelHit = VoiceSlideCancelGesture.shouldCancel(
                translationWidth: translation.width,
                threshold: VoiceSlideCancelGesture.walkieCancelThreshold,
                layoutDirection: layoutDirection
            )
            if cancelHit != isSlideCanceling {
                isSlideCanceling = cancelHit
                WalkieFeedback.detent()
            }
            let lockHit = !cancelHit && translation.height <= -64
            if lockHit != isApproachingLock {
                isApproachingLock = lockHit
                if lockHit {
                    tracker.markLockedDuringHold()
                    voiceRecordingVM.lockRecording(owner: WalkieTalkieOwner.pad)
                    padDragOffset = .zero
                    isApproachingLock = false
                    isSlideCanceling = false
                }
            }
        }
    }

    @MainActor
    static func handlePadDragEnded(
        canTalk: Bool,
        currentTarget: VoiceNoteTarget,
        voiceRecordingVM: VoiceRecordingViewModel,
        tracker: inout WalkiePadGestureTracker,
        activePadHoldGeneration: inout UInt64?,
        padDragOffset: inout CGSize,
        isSlideCanceling: inout Bool,
        isApproachingLock: inout Bool,
        completion: ((URL, VoiceNoteTarget?) -> Void)?
    ) {
        let startedByThisPress = tracker.pressStartedHold
        let lockedDuringThisPress = tracker.lockedDuringCurrentPress
        let expectedGeneration = activePadHoldGeneration
        let ownsUnlockedHold = pressOwnsUnlockedPadHold(
            in: voiceRecordingVM,
            startedByPress: startedByThisPress,
            expectedGeneration: expectedGeneration
        )
        let ownsGeneration = ownsPadGeneration(expectedGeneration, in: voiceRecordingVM)
        guard canTalk || ownsUnlockedHold || ownsGeneration || lockedDuringThisPress else { return }
        if tracker.endNormally() {
            return
        }
        activePadHoldGeneration = nil
        if !ownsUnlockedHold {
            isSlideCanceling = false
            isApproachingLock = false
            padDragOffset = .zero
            if (canTalk || ownsGeneration),
               isLockedPadHoldInTarget(
                   for: voiceRecordingVM,
                   currentTarget: currentTarget,
                   ownedPadHoldGeneration: expectedGeneration
               ) {
                voiceRecordingVM.stopLockedRecording(
                    owner: WalkieTalkieOwner.pad,
                    completion: completion
                )
            }
            return
        }
        let shouldCancel = isSlideCanceling
        isSlideCanceling = false
        isApproachingLock = false
        padDragOffset = .zero
        if shouldCancel {
            voiceRecordingVM.cancel(owner: WalkieTalkieOwner.pad)
        } else {
            voiceRecordingVM.finish(
                owner: WalkieTalkieOwner.pad,
                completion: completion
            )
        }
    }

    @MainActor
    static func handlePadAccessibilityAction(
        canTalk: Bool,
        currentTarget: VoiceNoteTarget,
        voiceRecordingVM: VoiceRecordingViewModel,
        activePadHoldGeneration: inout UInt64?,
        completion: ((URL, VoiceNoteTarget?) -> Void)?
    ) {
        let ownsActiveGeneration = ownsPadGeneration(activePadHoldGeneration, in: voiceRecordingVM)
        guard canTalk || ownsActiveGeneration else { return }
        if voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
            guard ownsActiveGeneration || matchesActiveTarget(voiceRecordingVM, currentTarget: currentTarget) else {
                return
            }
            activePadHoldGeneration = nil
            if voiceRecordingVM.isLockedRecording {
                voiceRecordingVM.stopLockedRecording(
                    owner: WalkieTalkieOwner.pad,
                    completion: completion
                )
            } else {
                voiceRecordingVM.finish(
                    owner: WalkieTalkieOwner.pad,
                    completion: completion
                )
            }
        } else if canTalk, voiceRecordingVM.state == .idle {
            voiceRecordingVM.start(
                shouldShow: true,
                target: currentTarget,
                owner: WalkieTalkieOwner.pad
            )
            activePadHoldGeneration = voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
                ? voiceRecordingVM.holdGeneration
                : nil
        }
    }

    /// Whether the user can switch channels from inside the Walkie-Talkie deck.
    /// Switching from a DM to Nearby dismisses the DM sheet cleanly; switching
    /// between DMs updates the active conversation in place.
    var allowsChannelSwitching: Bool = true
    /// True when embedded inside the Nearby Live Mesh Cockpit on iPhone Duo
    /// (hides modal close chrome and defers alerts to the root container).
    var isEmbedded: Bool = false

    @MainActor
    init(
        voiceRecordingVM: VoiceRecordingViewModel,
        allowsChannelSwitching: Bool = true,
        isEmbedded: Bool = false,
        services: AppViewServices? = nil
    ) {
        let resolvedServices = services ?? .live
        self.voiceRecordingVM = voiceRecordingVM
        self.allowsChannelSwitching = allowsChannelSwitching
        self.isEmbedded = isEmbedded
        self.pttPreferences = resolvedServices.pttPreferences
        #if os(iOS)
        self.systemPTT = resolvedServices.systemPTTChannelManager
        #endif
    }

    /// Modal sheet minimum frame on macOS; embedded split-layout panes must
    /// yield to the split column width/height instead of overflowing.
    static func macOSModalMinimumSize(isEmbedded: Bool) -> CGSize? {
        isEmbedded ? nil : CGSize(width: 380, height: 500)
    }

    #if os(iOS)
    /// Preferred modal sheet height on iOS so the header, live-mode card,
    /// push-to-talk pad, and bottom controls all fit with breathing room
    /// instead of overflowing `.medium` and clipping top/bottom chrome.
    static let iOSDefaultDetentHeight: CGFloat = 640
    static var iOSPresentationDetents: Set<PresentationDetent> {
        [.height(iOSDefaultDetentHeight), .large]
    }
    /// Extra clearance below iOS's visible drag indicator on modal sheets.
    static let iOSModalTopPadding: CGFloat = 24

    static func shouldShowSystemPTTControl(for systemPTT: SystemPTTChannelManager) -> Bool {
        systemPTT.isRuntimeSupported
    }

    @MainActor
    static func toggleSystemPTT(
        info: SystemPTTChannelInfo,
        systemPTT: SystemPTTChannelManager,
        pttPreferences: PTTPreferences? = nil,
        defaults: UserDefaults = .standard
    ) {
        guard systemPTT.status != .connecting else { return }
        if systemPTT.isActive {
            systemPTT.leaveCurrentChannel()
            return
        }
        guard !PTTSettings.liveVoiceEnabled(in: defaults) else {
            systemPTT.joinChannel(info)
            return
        }
        let expectedRevision = PTTSettings.liveVoiceRevision(in: defaults)
        systemPTT.joinChannel(info) {
            guard PTTSettings.liveVoiceRevision(in: defaults) == expectedRevision,
                  !PTTSettings.liveVoiceEnabled(in: defaults) else { return }
            if let pttPreferences {
                pttPreferences.setLiveVoiceEnabled(true)
            } else if defaults === UserDefaults.standard {
                PTTPreferences.shared.setLiveVoiceEnabled(true)
            } else {
                PTTSettings.setLiveVoiceEnabled(true, in: defaults)
            }
        }
    }
    #endif

    private var modalTopPadding: CGFloat {
        #if os(iOS)
        Self.iOSModalTopPadding
        #else
        ChromeMetrics.sheetHeaderTopPadding
        #endif
    }

    private var currentTarget: VoiceNoteTarget {
        if let peerID = privateConversationModel.selectedPeerID {
            return .privateChat(peerID)
        }
        return .publicMesh
    }

    #if os(iOS)
    private var currentChannelKey: String {
        if let peerID = privateConversationModel.selectedPeerID {
            return privateConversationModel.autoListenPolicyKey(for: peerID)
        }
        return "mesh.public"
    }
    #endif

    private var availability: ChatViewModel.LiveVoiceAvailability {
        conversationUIModel.currentLiveVoiceAvailability()
    }

    private var isLiveReady: Bool {
        switch availability {
        case .liveReadyPublic, .liveReadyDM, .liveReadyGroup:
            return true
        case .disabledByUser, .dmHandshaking, .dmOutOfRadioRange, .groupNoReachableMembers, .unsupported:
            return false
        }
    }

    private var activeTalker: String? {
        conversationUIModel.activeTalkerInCurrentContext(
            selectedPeerID: privateConversationModel.selectedPeerID
        )
    }

    private var currentChannelName: String {
        if let header = privateConversationModel.selectedHeaderState {
            return header.isGroupConversation ? header.displayName : "@\(header.displayName)"
        }
        return String(localized: "walkie.channel.nearby", defaultValue: "Nearby (#mesh)", comment: "Channel name for public Nearby mesh in the walkie-talkie deck")
    }

    private var reachableMeshPeers: [MeshPeerRow] {
        peerListModel.meshRows.filter { !$0.isMe && ($0.isConnected || $0.isReachable) && !$0.isBlocked }
    }

    private var statusDescriptor: (color: Color, icon: String, text: String) {
        switch availability {
        case .liveReadyPublic:
            let count = peerListModel.reachableMeshPeerCount
            return (
                palette.accent,
                "dot.radiowaves.left.and.right",
                String(
                    format: String(
                        localized: "walkie.status.live_nearby",
                        defaultValue: "Live · %lld nearby on Bluetooth mesh",
                        comment: "Status caption in the walkie-talkie deck when live broadcast is ready in Nearby"
                    ),
                    locale: .current,
                    count
                )
            )
        case .liveReadyDM:
            let name = privateConversationModel.selectedHeaderState?.displayName ?? ""
            return (
                palette.accent,
                "lock.fill",
                String(
                    format: String(
                        localized: "walkie.status.live_dm",
                        defaultValue: "Live · Encrypted direct channel with @%@",
                        comment: "Status caption in the walkie-talkie deck when live encrypted DM streaming is ready"
                    ),
                    locale: .current,
                    name
                )
            )
        case .liveReadyGroup(let reachableCount):
            return (
                palette.accent,
                "person.3.fill",
                String(
                    format: String(
                        localized: "walkie.status.live_group",
                        defaultValue: "Live · Streaming encrypted to %lld nearby group members",
                        comment: "Status caption in the walkie-talkie deck when live encrypted mesh group streaming is ready"
                    ),
                    locale: .current,
                    reachableCount
                )
            )
        case .groupNoReachableMembers:
            return (
                Color.orange,
                "person.3",
                String(
                    localized: "walkie.status.group_none_nearby",
                    defaultValue: "No group members in Bluetooth range · Saves local voice note",
                    comment: "Status caption when no members of a mesh group are currently reachable over Bluetooth"
                )
            )
        case .dmHandshaking:
            return (
                Color.orange,
                "lock.rotation",
                String(
                    localized: "walkie.status.handshaking",
                    defaultValue: "Securing session · Sends as voice note until connected",
                    comment: "Status caption when a mesh DM peer is still completing the Noise handshake"
                )
            )
        case .dmOutOfRadioRange:
            return (
                Color.orange,
                "antenna.radiowaves.left.and.right.slash",
                String(
                    localized: "walkie.status.out_of_range",
                    defaultValue: "Out of radio range · Sends as a voice note",
                    comment: "Status caption when the DM peer is not reachable over Bluetooth mesh"
                )
            )
        case .disabledByUser:
            return (
                palette.secondary,
                "waveform",
                String(
                    localized: "walkie.status.voice_note_mode",
                    defaultValue: "Voice note mode · Turn on Live to stream as you talk",
                    comment: "Status caption when live push-to-talk is toggled off"
                )
            )
        case .unsupported:
            return (
                palette.secondary,
                "mic.slash",
                String(
                    localized: "walkie.status.unsupported",
                    defaultValue: "Switch to Nearby or a Bluetooth DM to talk live",
                    comment: "Status caption when the current channel does not support live push-to-talk"
                )
            )
        }
    }

    var body: some View {
        Group {
            if let flex = flexLayout, !isEmbedded {
                // Flex / Tabletop radio posture: channel status & live talker
                // sit on the propped upper half above the crease; the tactile
                // push-to-talk deck & controls rest flat on the lower half.
                VStack(spacing: 0) {
                    VStack(spacing: 12) {
                        topHeader
                        liveModeCard
                        if let talker = activeTalker {
                            incomingTalkerBanner(nickname: talker)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, ChromeMetrics.sheetHeaderHorizontalPadding)
                    .padding(.top, ChromeMetrics.sheetHeaderTopPadding)
                    .frame(height: flex.topHeight)

                    ContentRowGap(height: flex.gapHeight)

                    VStack(spacing: 12) {
                        Spacer(minLength: 4)
                        pttCenterPad
                        Spacer(minLength: 4)
                        bottomControlsRow
                    }
                    .padding(.horizontal, ChromeMetrics.sheetHeaderHorizontalPadding)
                    .padding(.bottom, 16)
                    .frame(height: flex.bottomHeight)
                }
            } else {
                VStack(spacing: 10) {
                    topHeader
                        .layoutPriority(1)

                    liveModeCard
                        .layoutPriority(1)

                    if let talker = activeTalker {
                        incomingTalkerBanner(nickname: talker)
                            .layoutPriority(1)
                    }

                    Spacer(minLength: 0)

                    pttCenterPad

                    Spacer(minLength: 0)

                    bottomControlsRow
                        .layoutPriority(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.horizontal, ChromeMetrics.sheetHeaderHorizontalPadding)
                .padding(.top, isEmbedded ? 12 : modalTopPadding)
                .padding(.bottom, isEmbedded ? 16 : 14)
            }
        }
        .modifier(WalkieBackgroundModifier(isEmbedded: isEmbedded))
        .foregroundColor(palette.primary)
        .onAppear {
            #if os(iOS)
            if !isEmbedded {
                UIApplication.shared.isIdleTimerDisabled = true
            }
            #endif
        }
        .onDisappear {
            #if os(iOS)
            if !isEmbedded {
                UIApplication.shared.isIdleTimerDisabled = false
            }
            #endif
            padGestureTracker.reset()
            isSlideCanceling = false
            isApproachingLock = false
            padDragOffset = .zero
            Self.handlePadDisappear(
                voiceRecordingVM: voiceRecordingVM,
                activePadHoldGeneration: &activePadHoldGeneration
            )
        }
        .alert(
            Text(String(localized: "voice.error.title", defaultValue: "Recording error", comment: "Title of the voice recording error alert")),
            isPresented: Binding(
                get: { !isEmbedded && voiceRecordingVM.showAlert },
                set: { isPresented in
                    guard !isPresented, !isEmbedded, voiceRecordingVM.showAlert else { return }
                    Task { @MainActor in
                        voiceRecordingVM.showAlert = false
                    }
                }
            ),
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
    }

    // MARK: - Top Header

    private var topHeader: some View {
        HStack(spacing: 10) {
            if allowsChannelSwitching {
                Menu {
                    Button {
                        if privateConversationModel.selectedPeerID != nil {
                            privateConversationModel.endConversation()
                        }
                    } label: {
                        HStack {
                            Label(
                                String(localized: "walkie.channel.nearby", defaultValue: "Nearby (#mesh)", comment: "Channel name for public Nearby mesh in the walkie-talkie deck"),
                                systemImage: "antenna.radiowaves.left.and.right"
                            )
                            if privateConversationModel.selectedPeerID == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    if !reachableMeshPeers.isEmpty {
                        Section(
                            String(
                                localized: "walkie.channel.nearby_people",
                                defaultValue: "Nearby people",
                                comment: "Menu section listing mesh-reachable DM peers in the walkie-talkie channel picker"
                            )
                        ) {
                            ForEach(reachableMeshPeers) { peer in
                                Button {
                                    privateConversationModel.openConversation(for: peer.peerID)
                                } label: {
                                    HStack {
                                        Text(verbatim: "@\(peer.displayName)")
                                        if privateConversationModel.selectedPeerID?.toShort() == peer.peerID.toShort() {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if !peerListModel.groupRows.isEmpty {
                        Section(
                            String(
                                localized: "walkie.channel.groups",
                                defaultValue: "Groups",
                                comment: "Menu section listing mesh groups in the walkie-talkie channel picker"
                            )
                        ) {
                            ForEach(peerListModel.groupRows) { group in
                                Button {
                                    privateConversationModel.openConversation(for: group.peerID)
                                } label: {
                                    HStack {
                                        Text(verbatim: "#\(group.name)")
                                        if privateConversationModel.selectedPeerID == group.peerID {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "radio")
                            .font(.bitchatSystem(size: 14, weight: .semibold))
                            .foregroundColor(isLiveReady ? palette.accent : palette.secondary)
                        Text(currentChannelName)
                            .bitchatFont(size: 16, weight: .bold)
                            .foregroundColor(palette.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.bitchatSystem(size: 11, weight: .semibold))
                            .foregroundColor(palette.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(palette.cardBackground)
                    .overlay(
                        Capsule().stroke(palette.cardBorder, lineWidth: 1)
                    )
                    .clipShape(Capsule())
                }
                .menuStyle(.borderlessButton)
                .disabled(!Self.canSwitchChannel(for: voiceRecordingVM, allowsChannelSwitching: allowsChannelSwitching))
                .accessibilityLabel(
                    String(
                        localized: "walkie.accessibility.channel_picker",
                        defaultValue: "Switch walkie-talkie channel",
                        comment: "Accessibility label for the channel switcher button in the walkie-talkie deck"
                    )
                )
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "radio")
                        .font(.bitchatSystem(size: 14, weight: .semibold))
                        .foregroundColor(isLiveReady ? palette.accent : palette.secondary)
                    Text(currentChannelName)
                        .bitchatFont(size: 16, weight: .bold)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if !isEmbedded {
                SheetCloseButton {
                    dismiss()
                }
                .foregroundColor(palette.primary)
            }
        }
    }

    // MARK: - Live Mode Card

    private var liveModeCard: some View {
        let status = statusDescriptor
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "walkie.toggle.title",
                            defaultValue: "Live Walkie-Talkie",
                            comment: "Toggle title in the walkie-talkie deck to arm real-time voice streaming"
                        )
                    )
                    .bitchatFont(size: 14, weight: .semibold)
                    .foregroundColor(palette.primary)

                    Text(
                        pttPreferences.liveVoiceEnabled
                        ? String(
                            localized: "walkie.toggle.subtitle_on",
                            defaultValue: "Streams as you speak · Incoming live voice plays aloud",
                            comment: "Subtitle when Live Walkie-Talkie is turned on"
                        )
                        : String(
                            localized: "walkie.toggle.subtitle_off",
                            defaultValue: "Off · Holding records a normal voice note",
                            comment: "Subtitle when Live Walkie-Talkie is turned off"
                        )
                    )
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Toggle(
                    String(
                        localized: "walkie.toggle.title",
                        defaultValue: "Live Walkie-Talkie",
                        comment: "Toggle title in the walkie-talkie deck to arm real-time voice streaming"
                    ),
                    isOn: Binding(
                        get: { pttPreferences.liveVoiceEnabled },
                        set: { pttPreferences.setLiveVoiceEnabled($0) }
                    )
                )
                .labelsHidden()
                .tint(palette.accent)
                .accessibilityLabel(
                    String(
                        localized: "walkie.toggle.title",
                        defaultValue: "Live Walkie-Talkie",
                        comment: "Toggle title in the walkie-talkie deck to arm real-time voice streaming"
                    )
                )
                .accessibilityHint(
                    pttPreferences.liveVoiceEnabled
                    ? String(
                        localized: "walkie.toggle.subtitle_on",
                        defaultValue: "Streams as you speak · Incoming live voice plays aloud",
                        comment: "Subtitle when Live Walkie-Talkie is turned on"
                    )
                    : String(
                        localized: "walkie.toggle.subtitle_off",
                        defaultValue: "Off · Holding records a normal voice note",
                        comment: "Subtitle when Live Walkie-Talkie is turned off"
                    )
                )
            }

            Divider().opacity(0.4)

            HStack(spacing: 6) {
                Image(systemName: status.icon)
                    .font(.bitchatSystem(size: 11, weight: .semibold))
                    .foregroundColor(status.color)
                Text(verbatim: status.text)
                    .bitchatFont(size: 11, weight: .medium)
                    .foregroundColor(palette.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if pttPreferences.liveVoiceEnabled {
                    if privateConversationModel.selectedPeerID == nil {
                        Button {
                            pttPreferences.setPublicAutoPlayEnabled(!pttPreferences.publicAutoPlayEnabled)
                            WalkieFeedback.detent()
                        } label: {
                            Text(
                                pttPreferences.publicAutoPlayEnabled
                                ? String(localized: "walkie.public_autoplay.on", defaultValue: "Public Auto-Play On", comment: "Compact pill when public Nearby speaker autoplay is enabled")
                                : String(localized: "walkie.public_autoplay.off", defaultValue: "Public Auto-Play Off", comment: "Compact pill when public Nearby speaker autoplay is disabled")
                            )
                            .bitchatFont(size: 10, weight: .semibold)
                            .foregroundColor(pttPreferences.publicAutoPlayEnabled ? palette.accent : palette.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule().fill(
                                    pttPreferences.publicAutoPlayEnabled
                                    ? palette.accent.opacity(0.14)
                                    : palette.secondary.opacity(0.14)
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    } else if let peerID = privateConversationModel.selectedPeerID {
                        let policy = privateConversationModel.autoListenPolicy(for: peerID)
                        Menu {
                            ForEach(PTTAutoListenPolicy.allCases) { option in
                                Button {
                                    privateConversationModel.setAutoListenPolicy(option, for: peerID)
                                } label: {
                                    HStack {
                                        Text(option.displayName)
                                        if policy == option {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(policy.shortLabel)
                                    .bitchatFont(size: 10, weight: .semibold)
                                Image(systemName: "chevron.down")
                                    .font(.bitchatSystem(size: 8, weight: .semibold))
                            }
                            .foregroundColor(policy == .never ? palette.secondary : palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(palette.accent.opacity(0.12)))
                        }
                        .menuStyle(.borderlessButton)
                        .accessibilityLabel(
                            String(
                                localized: "contact.detail.walkie_autolisten",
                                defaultValue: "Walkie-Talkie Auto-Play",
                                comment: "Row label for per-chat live voice auto-play setting"
                            )
                        )
                        .accessibilityValue(policy.displayName)
                    }
                }
            }
        }
        .padding(12)
        .background(palette.cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.cardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Incoming Talker Banner

    private func incomingTalkerBanner(nickname: String) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
                .modifier(PulsingOpacityModifier(active: true))

            Text(
                String(
                    format: String(
                        localized: "walkie.banner.speaking",
                        defaultValue: "@%@ is talking live",
                        comment: "Banner announcing who is streaming live voice right now"
                    ),
                    locale: .current,
                    nickname
                )
            )
            .bitchatFont(size: 13, weight: .semibold)
            .foregroundColor(palette.primary)
            .lineLimit(1)

            Spacer()

            LiveVoiceBadge()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.red.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.red.opacity(0.3), lineWidth: 1)
        )
    }

    // MARK: - Center Push-to-Talk Pad

    private var isPadActiveInCurrentChannel: Bool {
        Self.isPadShowingActiveTransmission(
            for: voiceRecordingVM,
            currentTarget: currentTarget,
            ownedPadHoldGeneration: activePadHoldGeneration
        )
    }

    private var isLockedPadInCurrentChannel: Bool {
        Self.isLockedPadHoldInTarget(
            for: voiceRecordingVM,
            currentTarget: currentTarget,
            ownedPadHoldGeneration: activePadHoldGeneration
        )
    }

    private var padFillColor: Color {
        if isSlideCanceling { return .orange }
        if isPadActiveInCurrentChannel { return .red }
        if activeTalker != nil { return Color.red.opacity(0.7) }
        return isLiveReady ? palette.accent : palette.secondary.opacity(0.85)
    }

    private var padForegroundColor: Color {
        if isSlideCanceling || isPadActiveInCurrentChannel || activeTalker != nil {
            return .white
        }
        return palette.accentForeground
    }

    private var pttCenterPad: some View {
        let canTalk = conversationUIModel.canSendVoiceInCurrentContext && availability != .unsupported
        let isPadActive = isPadActiveInCurrentChannel
        let isForeignHoldActive = voiceRecordingVM.holdOwner != nil
            && !(voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
                 && Self.matchesOrOwnsActivePadTarget(
                     voiceRecordingVM,
                     currentTarget: currentTarget,
                     ownedPadHoldGeneration: activePadHoldGeneration
                 ))
        return VStack(spacing: 12) {
            ZStack {
                // Voice-reactive outer halo ring isolated in its own view so
                // 60Hz `audioLevel` metering only redraws the halo circle.
                PTTAudioHaloView(
                    voiceRecordingVM: voiceRecordingVM,
                    fillColor: padFillColor,
                    isShowingActiveTransmission: isPadActive
                )

                // Secondary crisp guide ring
                Circle()
                    .stroke(padFillColor.opacity(0.35), lineWidth: 2)
                    .frame(width: 184, height: 184)

                // Primary tactile push-to-talk circle
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [padFillColor, padFillColor.opacity(0.82)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 168, height: 168)
                    .shadow(color: padFillColor.opacity(0.35), radius: isPadActive ? 18 : 10, y: 4)
                    .scaleEffect(isPadActive ? 0.96 : 1.0)
                    .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isPadActive)

                VStack(spacing: 8) {
                    Image(systemName: padCenterIcon)
                        .font(.bitchatSystem(size: 40, weight: .semibold))
                        .foregroundColor(padForegroundColor)

                    if isPadActive {
                        if isSlideCanceling {
                            Text(
                                String(
                                    localized: "walkie.hud.release_to_cancel",
                                    defaultValue: "Release to cancel",
                                    comment: "Prompt when user slid left past cancel threshold"
                                )
                            )
                            .bitchatFont(size: 12, weight: .bold)
                            .foregroundColor(padForegroundColor)
                        } else {
                            TimelineView(.periodic(from: .now, by: 0.05)) { context in
                                Text(voiceRecordingVM.formattedDuration(for: context.date))
                                    .bitchatFont(size: 16, weight: .bold)
                                    .foregroundColor(padForegroundColor)
                                    .monospacedDigit()
                            }
                            Text(
                                isLockedPadInCurrentChannel
                                ? String(localized: "walkie.pad.tap_to_send", defaultValue: "Tap to send", comment: "Prompt on the locked walkie-talkie button")
                                : (voiceRecordingVM.isLiveStreaming
                                    ? String(localized: "walkie.pad.on_air", defaultValue: "LIVE · ON AIR", comment: "Status shown on the walkie-talkie pad while transmitting live")
                                    : String(localized: "walkie.pad.recording", defaultValue: "RECORDING", comment: "Status shown on the walkie-talkie pad while recording a voice note"))
                            )
                            .bitchatFont(size: 11, weight: .bold)
                            .foregroundColor(padForegroundColor.opacity(0.92))
                        }
                    } else {
                        Text(
                            isLiveReady
                            ? String(localized: "walkie.pad.hold_live", defaultValue: "Hold to Talk", comment: "Idle label on the walkie-talkie button when live mode is armed")
                            : String(localized: "walkie.pad.hold_record", defaultValue: "Hold to Record", comment: "Idle label on the walkie-talkie button when voice-note fallback is active")
                        )
                        .bitchatFont(size: 14, weight: .bold)
                        .foregroundColor(padForegroundColor)
                    }
                }
            }
            .offset(
                x: VoiceSlideCancelGesture.visualDragOffsetX(
                    translationWidth: padDragOffset.width,
                    damping: 0.25,
                    maxMagnitude: 28,
                    layoutDirection: layoutDirection
                ),
                y: max(-24, min(0, padDragOffset.height * 0.25))
            )
            .opacity((canTalk && !isForeignHoldActive) ? 1.0 : 0.45)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPadPressed) { _, pressed, _ in
                        pressed = true
                    }
                    .onChanged { value in
                        Self.handlePadDragChanged(
                            translation: value.translation,
                            layoutDirection: layoutDirection,
                            canTalk: canTalk,
                            currentTarget: currentTarget,
                            voiceRecordingVM: voiceRecordingVM,
                            tracker: &padGestureTracker,
                            activePadHoldGeneration: &activePadHoldGeneration,
                            padDragOffset: &padDragOffset,
                            isSlideCanceling: &isSlideCanceling,
                            isApproachingLock: &isApproachingLock
                        )
                    }
                    .onEnded { _ in
                        Self.handlePadDragEnded(
                            canTalk: canTalk,
                            currentTarget: currentTarget,
                            voiceRecordingVM: voiceRecordingVM,
                            tracker: &padGestureTracker,
                            activePadHoldGeneration: &activePadHoldGeneration,
                            padDragOffset: &padDragOffset,
                            isSlideCanceling: &isSlideCanceling,
                            isApproachingLock: &isApproachingLock,
                            completion: conversationUIModel.sendVoiceNote(at:target:)
                        )
                    }
            )
            .onChange(of: isPadPressed) { _, pressed in
                // System touch cancellation (incoming call, alert, mic permission
                // prompt, or sheet dismissal) resets `@GestureState` without
                // firing `DragGesture.onEnded`. Cancel unlocked holds cleanly.
                let action = padGestureTracker.handleGestureStateChanged(
                    isPressed: pressed,
                    isLockedRecording: isLockedPadInCurrentChannel
                )
                if action == .cancelActiveHold {
                    activePadHoldGeneration = nil
                    isSlideCanceling = false
                    isApproachingLock = false
                    padDragOffset = .zero
                    voiceRecordingVM.cancel(owner: WalkieTalkieOwner.pad)
                }
            }
            .accessibilityLabel(
                isLiveReady
                ? String(localized: "walkie.pad.hold_live", defaultValue: "Hold to Talk", comment: "Accessibility label for the push-to-talk pad")
                : String(localized: "walkie.pad.hold_record", defaultValue: "Hold to Record", comment: "Accessibility label for the voice note pad")
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                Self.handlePadAccessibilityAction(
                    canTalk: canTalk,
                    currentTarget: currentTarget,
                    voiceRecordingVM: voiceRecordingVM,
                    activePadHoldGeneration: &activePadHoldGeneration,
                    completion: conversationUIModel.sendVoiceNote(at:target:)
                )
            }

            // Secondary gesture hint / locked-mode cancel action
            switch Self.secondaryControl(
                for: voiceRecordingVM,
                currentTarget: currentTarget,
                ownedPadHoldGeneration: activePadHoldGeneration
            ) {
            case .lockedCancel:
                Button(role: .destructive) {
                    activePadHoldGeneration = nil
                    voiceRecordingVM.cancel(owner: WalkieTalkieOwner.pad)
                } label: {
                    Label(
                        String(localized: "common.cancel", defaultValue: "Cancel", comment: "Cancel locked recording"),
                        systemImage: "xmark.circle.fill"
                    )
                    .bitchatFont(size: 13, weight: .semibold)
                    .foregroundColor(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.red.opacity(0.14)))
                }
                .buttonStyle(.plain)
            case .activeGestureHint:
                Text(
                    String(
                        localized: "walkie.pad.gesture_hint",
                        defaultValue: "↑ Slide up to lock · ← Slide left to cancel",
                        comment: "Gesture guidance shown below the push-to-talk pad while holding"
                    )
                )
                .bitchatFont(size: 12)
                .foregroundColor(palette.secondary)
            case .foreignActiveHidden:
                padIdleHintLabel
                    .hidden()
                    .accessibilityHidden(true)
            case .briefHint(let hint):
                Text(verbatim: hint)
                    .bitchatFont(size: 12, weight: .medium)
                    .foregroundColor(palette.accent)
            case .idleHint:
                padIdleHintLabel
            }
        }
    }

    private var padIdleHintLabel: some View {
        Text(
            String(
                localized: "walkie.pad.idle_hint",
                defaultValue: "Press and hold to talk · Release to send",
                comment: "Idle guidance shown below the push-to-talk pad"
            )
        )
        .bitchatFont(size: 12)
        .foregroundColor(palette.secondary)
    }

    private var padCenterIcon: String {
        if isSlideCanceling { return "trash.fill" }
        if isLockedPadInCurrentChannel {
            return "lock.fill"
        }
        if isPadActiveInCurrentChannel {
            return voiceRecordingVM.isLiveStreaming ? "dot.radiowaves.left.and.right" : "waveform"
        }
        return "mic.fill"
    }

    // MARK: - Bottom Quick Controls

    private var bottomControlsRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    pttPreferences.toggleAutoListenMuted()
                    if pttPreferences.isAutoListenMuted {
                        conversationUIModel.muteActiveLiveVoicePlayback()
                    }
                    WalkieFeedback.detent()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: pttPreferences.isAutoListenMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.bitchatSystem(size: 13, weight: .semibold))
                        Text(
                            pttPreferences.isAutoListenMuted
                            ? String(localized: "walkie.control.speaker_muted", defaultValue: "Speaker muted", comment: "Walkie-talkie control pill when incoming live audio is muted")
                            : String(localized: "walkie.control.listening", defaultValue: "Listening aloud", comment: "Walkie-talkie control pill when incoming live audio will play aloud")
                        )
                        .bitchatFont(size: 12, weight: .semibold)
                        .lineLimit(1)
                    }
                    .foregroundColor(pttPreferences.isAutoListenMuted ? palette.secondary : palette.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .background(palette.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(
                                pttPreferences.isAutoListenMuted ? palette.cardBorder : palette.accent.opacity(0.4),
                                lineWidth: 1
                            )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    pttPreferences.setToneCuesEnabled(!pttPreferences.toneCuesEnabled)
                    WalkieFeedback.detent()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: pttPreferences.toneCuesEnabled ? "bell.badge.fill" : "bell.slash")
                            .font(.bitchatSystem(size: 13, weight: .semibold))
                        Text(
                            pttPreferences.toneCuesEnabled
                            ? String(localized: "walkie.control.chirp_on", defaultValue: "Cue tones on", comment: "Walkie-talkie control pill when mic-key cue tones are enabled")
                            : String(localized: "walkie.control.chirp_off", defaultValue: "Cue tones off", comment: "Walkie-talkie control pill when mic-key cue tones are disabled")
                        )
                        .bitchatFont(size: 12, weight: .semibold)
                        .lineLimit(1)
                    }
                    .foregroundColor(pttPreferences.toneCuesEnabled ? palette.primary : palette.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .background(palette.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(palette.cardBorder, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            #if os(iOS)
            if Self.shouldShowSystemPTTControl(for: systemPTT) {
                systemPTTControlRow
            }
            #endif
        }
    }

    #if os(iOS)
    private var systemPTTControlRow: some View {
        let isConnecting = (systemPTT.status == .connecting)
        return VStack(spacing: 4) {
            Button {
                Self.toggleSystemPTT(
                    info: SystemPTTChannelInfo(
                        channelKey: currentChannelKey,
                        displayName: currentChannelName,
                        target: currentTarget
                    ),
                    systemPTT: systemPTT,
                    pttPreferences: pttPreferences
                )
                WalkieFeedback.detent()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: systemPTT.isActive ? "lock.open.display" : "iphone.radiowaves.left.and.right")
                        .font(.bitchatSystem(size: 13, weight: .semibold))
                    Text(
                        systemPTT.isActive
                        ? String(localized: "walkie.system_ptt.active", defaultValue: "Pinned to Lock Screen · Tap to Unpin", comment: "Button when iOS PushToTalk channel is active on Lock Screen and Dynamic Island")
                        : String(localized: "walkie.system_ptt.join", defaultValue: "Pin to Lock Screen & Dynamic Island", comment: "Button to join iOS system PushToTalk channel")
                    )
                    .bitchatFont(size: 12, weight: .semibold)
                    .lineLimit(1)
                }
                .foregroundColor(systemPTT.isActive ? palette.accent : palette.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .padding(.horizontal, 12)
                .background(palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            systemPTT.isActive ? palette.accent.opacity(0.5) : palette.cardBorder,
                            lineWidth: 1
                        )
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isConnecting)

            if case .unavailable(let reason) = systemPTT.status {
                Text(verbatim: reason)
                    .bitchatFont(size: 10)
                    .foregroundColor(palette.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    #endif
}

/// Isolates 60Hz `voiceRecordingVM.audioLevel` observation so live mic metering
/// only invalidates this 196pt halo instead of the full walkie-talkie sheet.
private struct PTTAudioHaloView: View {
    var voiceRecordingVM: VoiceRecordingViewModel
    let fillColor: Color
    let isShowingActiveTransmission: Bool

    private var outerHaloScale: CGFloat {
        guard isShowingActiveTransmission else { return 1.0 }
        return 1.08 + CGFloat(voiceRecordingVM.audioLevel) * 0.28
    }

    var body: some View {
        Circle()
            .fill(fillColor.opacity(isShowingActiveTransmission ? 0.22 : 0.08))
            .frame(width: 196, height: 196)
            .scaleEffect(outerHaloScale)
            .animation(.easeOut(duration: 0.08), value: voiceRecordingVM.audioLevel)
            .animation(.easeOut(duration: 0.16), value: isShowingActiveTransmission)
    }
}

private struct WalkieBackgroundModifier: ViewModifier {
    let isEmbedded: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEmbedded {
            content
        } else {
            #if os(macOS)
            if let minimum = WalkieTalkieSheetView.macOSModalMinimumSize(isEmbedded: false) {
                content
                    .themedSheetBackground()
                    .frame(minWidth: minimum.width, minHeight: minimum.height)
            } else {
                content.themedSheetBackground()
            }
            #else
            content.themedSheetBackground()
            #endif
        }
    }
}
