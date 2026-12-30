//
// WalkieTalkieSheetView+Controls.swift
// bitchat
//

import SwiftUI
#if os(iOS)
import UIKit
#endif

extension WalkieTalkieSheetView {
    // MARK: - Live Mode Card

    var liveModeCard: some View {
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

    func incomingTalkerBanner(nickname: String) -> some View {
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

    private var padFillColor: Color {
        if isSlideCanceling { return .orange }
        if voiceRecordingVM.state.isActive { return .red }
        if activeTalker != nil { return Color.red.opacity(0.7) }
        return isLiveReady ? palette.accent : palette.secondary.opacity(0.85)
    }

    private var padForegroundColor: Color {
        if isSlideCanceling || voiceRecordingVM.state.isActive || activeTalker != nil {
            return .white
        }
        return palette.accentForeground
    }

    var pttCenterPad: some View {
        let canTalk = conversationUIModel.canSendVoiceInCurrentContext && availability != .unsupported
        return VStack(spacing: 12) {
            ZStack {
                // Voice-reactive outer halo ring isolated in its own view so
                // 60Hz `audioLevel` metering only redraws the halo circle.
                PTTAudioHaloView(
                    voiceRecordingVM: voiceRecordingVM,
                    fillColor: padFillColor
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
                    .shadow(color: padFillColor.opacity(0.35), radius: voiceRecordingVM.state.isActive ? 18 : 10, y: 4)
                    .scaleEffect(voiceRecordingVM.state.isActive ? 0.96 : 1.0)
                    .animation(.spring(response: 0.22, dampingFraction: 0.72), value: voiceRecordingVM.state.isActive)

                VStack(spacing: 8) {
                    Image(systemName: padCenterIcon)
                        .font(.bitchatSystem(size: 40, weight: .semibold))
                        .foregroundColor(padForegroundColor)

                    if voiceRecordingVM.state.isActive {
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
                                voiceRecordingVM.isLockedRecording && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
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
            .opacity(canTalk ? 1.0 : 0.45)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPadPressed) { _, pressed, _ in
                        pressed = true
                    }
                    .onChanged { value in
                        guard canTalk else { return }
                        if voiceRecordingVM.isLockedRecording && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
                            return
                        }
                        if !padGestureTracker.pressStartedHold && voiceRecordingVM.state == .idle {
                            padGestureTracker.beginHold()
                            voiceRecordingVM.start(
                                shouldShow: true,
                                target: currentTarget,
                                owner: WalkieTalkieOwner.pad
                            )
                            activePadHoldGeneration = voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
                                ? voiceRecordingVM.holdGeneration
                                : nil
                        }
                        if voiceRecordingVM.state.isActive && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
                            padDragOffset = value.translation
                            let cancelHit = VoiceSlideCancelGesture.shouldCancel(
                                translationWidth: value.translation.width,
                                threshold: VoiceSlideCancelGesture.walkieCancelThreshold,
                                layoutDirection: layoutDirection
                            )
                            if cancelHit != isSlideCanceling {
                                isSlideCanceling = cancelHit
                                WalkieFeedback.detent()
                            }
                            let lockHit = !cancelHit && value.translation.height <= -64
                            if lockHit != isApproachingLock {
                                isApproachingLock = lockHit
                                if lockHit {
                                    padGestureTracker.markLockedDuringHold()
                                    voiceRecordingVM.lockRecording(owner: WalkieTalkieOwner.pad)
                                    padDragOffset = .zero
                                    isApproachingLock = false
                                    isSlideCanceling = false
                                }
                            }
                        }
                    }
                    .onEnded { _ in
                        guard canTalk else { return }
                        activePadHoldGeneration = nil
                        if padGestureTracker.endNormally() {
                            return
                        }
                        if voiceRecordingVM.isLockedRecording && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
                            // Tapping the locked pad stops and sends.
                            voiceRecordingVM.stopLockedRecording(
                                owner: WalkieTalkieOwner.pad,
                                completion: conversationUIModel.sendVoiceNote(at:target:)
                            )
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
                                completion: conversationUIModel.sendVoiceNote(at:target:)
                            )
                        }
                    }
            )
            .onChange(of: isPadPressed) { _, pressed in
                // System touch cancellation (incoming call, alert, mic permission
                // prompt, or sheet dismissal) resets `@GestureState` without
                // firing `DragGesture.onEnded`. Cancel unlocked holds cleanly.
                let action = padGestureTracker.handleGestureStateChanged(
                    isPressed: pressed,
                    isLockedRecording: voiceRecordingVM.isLockedRecording && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad)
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
                guard canTalk else { return }
                if voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
                    activePadHoldGeneration = nil
                    if voiceRecordingVM.isLockedRecording {
                        voiceRecordingVM.stopLockedRecording(
                            owner: WalkieTalkieOwner.pad,
                            completion: conversationUIModel.sendVoiceNote(at:target:)
                        )
                    } else {
                        voiceRecordingVM.finish(
                            owner: WalkieTalkieOwner.pad,
                            completion: conversationUIModel.sendVoiceNote(at:target:)
                        )
                    }
                } else if voiceRecordingVM.state == .idle {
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

            // Secondary gesture hint / locked-mode cancel action
            switch Self.secondaryControl(for: voiceRecordingVM) {
            case .lockedCancel:
                Button(role: .destructive) {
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
        if voiceRecordingVM.isLockedRecording && voiceRecordingVM.isOwned(by: WalkieTalkieOwner.pad) {
            return "lock.fill"
        }
        if voiceRecordingVM.state.isActive {
            return voiceRecordingVM.isLiveStreaming ? "dot.radiowaves.left.and.right" : "waveform"
        }
        return "mic.fill"
    }

    // MARK: - Bottom Quick Controls

    var bottomControlsRow: some View {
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
    var systemPTTControlRow: some View {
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
                    let idleSymbol = UIDevice.current.userInterfaceIdiom == .pad
                        ? "ipad.radiowaves.left.and.right"
                        : "iphone.radiowaves.left.and.right"
                    Image(systemName: systemPTT.isActive ? "lock.open.display" : idleSymbol)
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

    private var outerHaloScale: CGFloat {
        guard voiceRecordingVM.state.isActive else { return 1.0 }
        return 1.08 + CGFloat(voiceRecordingVM.audioLevel) * 0.28
    }

    var body: some View {
        Circle()
            .fill(fillColor.opacity(voiceRecordingVM.state.isActive ? 0.22 : 0.08))
            .frame(width: 196, height: 196)
            .scaleEffect(outerHaloScale)
            .animation(.easeOut(duration: 0.08), value: voiceRecordingVM.audioLevel)
            .animation(.easeOut(duration: 0.16), value: voiceRecordingVM.state.isActive)
    }
}

struct WalkieBackgroundModifier: ViewModifier {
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
