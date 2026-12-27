//
// CrewCheckInBar.swift
// bitchat
//
// Floats at the bottom of the crew radar: one tap tells the crew how we are, and
// SOS goes out once it is held for a moment, quick but not by accident.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewCheckInBar: View {
    /// Our last check-in, while the crew still sees it.
    let ownStatus: CrewCheckInStatus?
    let isSharing: Bool
    let hasFailed: Bool
    /// Help was asked for without a location, which the crew would need.
    let offersShare: Bool
    let crewName: String
    let onCheckIn: (CrewCheckInStatus) -> Void
    let onHoldSOS: () -> Void
    let onStartShare: () -> Void

    @ThemedPalette private var palette
    @CrewAlertColor private var alertColor
    /// Counts taps on SOS that were too short. Each shows how it works for a moment.
    @State private var shortTaps = 0
    @State private var showsHoldHint = false
    /// The offer to share was turned down, until the next check-in.
    @State private var hidesOffer = false

    var body: some View {
        VStack(spacing: 10) {
            notice
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    ForEach([CrewCheckInStatus.safe, .moving, .atMeetup, .needHelp]) { status in
                        CrewCheckInButton(status: status, isSelected: ownStatus == status) { onCheckIn(status) }
                            .accessibilityHint(CrewRadarText.checkInHint(withLocation: isSharing))
                    }
                }
                .padding(4)
                .crewFloatingCapsule()
                CrewHoldForSOSButton(
                    isSent: ownStatus == .sos,
                    onHold: {
                        showsHoldHint = false
                        onHoldSOS()
                    },
                    onShortTap: { shortTaps += 1 },
                    onActivate: { onCheckIn(.sos) }
                )
            }
            .frame(maxWidth: 460)
            // Like a tab bar: it keeps its size, and very large text shows on a long press.
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        // The list fades out below the bar, so that nothing reads through it.
        .background {
            LinearGradient(
                stops: [
                    .init(color: palette.background.opacity(0), location: 0),
                    .init(color: palette.background.opacity(0.94), location: 0.3)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
        .onChange(of: ownStatus) { hidesOffer = false }
        .sensoryFeedback(.selection, trigger: ownStatus)
        .task(id: shortTaps) {
            guard shortTaps > 0 else { return }
            showsHoldHint = true
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { showsHoldHint = false }
        }
        .animation(.easeOut(duration: 0.2), value: showsHoldHint)
    }

    @ViewBuilder
    private var notice: some View {
        if hasFailed {
            pill(CrewRadarText.checkInFailed, icon: "exclamationmark.triangle.fill")
        } else if showsHoldHint {
            pill(CrewRadarText.holdForSOS, icon: CrewRadarText.icon(.sos))
        } else if offersShare, !hidesOffer {
            offer
        }
    }

    private func pill(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .bitchatFont(size: 13, weight: .semibold)
            .foregroundColor(alertColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .crewFloatingCapsule()
    }

    private var offer: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(CrewRadarText.offerShareTitle)
                    .bitchatFont(size: 14, weight: .semibold)
                    .foregroundColor(palette.primary)
                Text(verbatim: CrewRadarText.offerShareMessage(crew: crewName))
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onStartShare) {
                Text(CrewRadarText.offerShareAction)
                    .bitchatFont(size: 14, weight: .semibold)
                    .foregroundColor(palette.accentForeground)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
                    .background(palette.accent, in: Capsule())
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { hidesOffer = true } label: {
                Image(systemName: "xmark")
                    .font(.bitchatSystem(size: 12, weight: .semibold))
                    .foregroundColor(palette.secondary)
                    .frame(width: 28, height: 40)
                    .contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "common.close"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .themedOverlayPanel()
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

private struct CrewCheckInButton: View {
    let status: CrewCheckInStatus
    let isSelected: Bool
    let action: () -> Void

    @ThemedPalette private var palette
    @CrewAlertColor private var alertColor

    private var tint: Color { status.isUrgent ? alertColor : palette.accent }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: CrewRadarText.icon(status))
                    .symbolVariant(isSelected ? .fill : .none)
                    .font(.bitchatSystem(size: 18, weight: .medium))
                    .frame(height: 21)
                    // A checkmark symbol would make VoiceOver say "selected".
                    .accessibilityHidden(true)
                Text(CrewRadarText.status(status))
                    .bitchatFont(size: 10, weight: .semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundColor(isSelected ? tint : palette.primary)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(isSelected ? tint.opacity(0.14) : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(CrewRadarText.status(status))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            Label(CrewRadarText.status(status), systemImage: CrewRadarText.icon(status))
        }
    }
}

private struct CrewHoldForSOSButton: View {
    /// The crew sees our SOS.
    let isSent: Bool
    /// Held long enough.
    let onHold: () -> Void
    /// Let go too early.
    let onShortTap: () -> Void
    /// Activated without holding, by VoiceOver, Switch Control or a keyboard.
    /// There is no hold to protect from a mistake, so ask first.
    let onActivate: () -> Void

    private static let holdSeconds: TimeInterval = 1.5

    @State private var isHolding = false
    @State private var pressedAt = Date.distantPast
    @State private var ticks = 0
    @State private var sentCount = 0

    var body: some View {
        VStack(spacing: 0) {
            Text(CrewRadarText.status(.sos))
                .bitchatFont(size: 16, weight: .heavy)
            if isSent {
                Image(systemName: "checkmark")
                    .font(.bitchatSystem(size: 11, weight: .heavy))
            } else {
                Text(CrewRadarText.hold)
                    .bitchatFont(size: 10, weight: .semibold)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .foregroundColor(.white)
        .padding(.horizontal, 7)
        .frame(width: 60, height: 60)
        .background(CrewAlertColor.fill, in: Circle())
        .overlay {
            Circle()
                .trim(from: 0, to: isHolding ? 1 : 0)
                .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(3)
                .opacity(isHolding ? 1 : 0)
                // Shows the time. The gesture measures it, so a changed or
                // missing animation never sends early.
                .animation(isHolding ? .linear(duration: Self.holdSeconds) : .easeOut(duration: 0.2), value: isHolding)
        }
        // Grows out from under the finger.
        .scaleEffect(isHolding ? 1.2 : 1)
        .animation(.easeOut(duration: 0.2), value: isHolding)
        .contentShape(Circle())
        .onLongPressGesture(minimumDuration: Self.holdSeconds, maximumDistance: 60) {
            isHolding = false
            sentCount += 1
            onHold()
        } onPressingChanged: { isPressing in
            if isPressing {
                pressedAt = Date()
            } else if Date().timeIntervalSince(pressedAt) < Self.holdSeconds * 0.9 {
                onShortTap()
            }
            isHolding = isPressing
        }
        .task(id: isHolding) {
            guard isHolding else { return }
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: ticks)
        .sensoryFeedback(.success, trigger: sentCount)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(CrewRadarText.holdForSOS)
        .accessibilityAddTraits(isSent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onActivate)
    }
}

extension View {
    /// Glass, or in Matrix a bordered capsule that hides what scrolls below it.
    func crewFloatingCapsule() -> some View {
        modifier(CrewFloatingCapsule())
    }
}

private struct CrewFloatingCapsule: ViewModifier {
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    func body(content: Content) -> some View {
        content
            .themedStatusPill()
            .background {
                if !theme.usesGlassChrome { Capsule().fill(palette.background) }
            }
    }
}
