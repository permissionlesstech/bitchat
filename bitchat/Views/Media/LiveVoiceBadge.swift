//
// LiveVoiceBadge.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// Slow opacity pulse for live-voice indicators (composer HUD, bubble badge) and the globe crosshair.
struct PulsingOpacityModifier: ViewModifier {
    let active: Bool
    let minOpacity: Double
    let pausedOpacity: Double
    let pulseAnimation: Animation
    let pauseAnimation: Animation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    init(
        active: Bool,
        minOpacity: Double = 0.35,
        pausedOpacity: Double = 1.0,
        pulseAnimation: Animation = .easeInOut(duration: 0.7).repeatForever(autoreverses: true),
        pauseAnimation: Animation = .default
    ) {
        self.active = active
        self.minOpacity = minOpacity
        self.pausedOpacity = pausedOpacity
        self.pulseAnimation = pulseAnimation
        self.pauseAnimation = pauseAnimation
    }

    func body(content: Content) -> some View {
        content
            .opacity((dimmed && !reduceMotion) ? minOpacity : 1.0)
            .animation(reduceMotion ? nil : (active ? pulseAnimation : pauseAnimation), value: dimmed)
            .opacity(active ? 1.0 : pausedOpacity)
            .animation(reduceMotion ? nil : pauseAnimation, value: active)
            .onAppear {
                dimmed = active && !reduceMotion
            }
            .onChange(of: active) { _, nowActive in
                dimmed = nowActive && !reduceMotion
            }
            .onChange(of: reduceMotion) { _, nowReduced in
                dimmed = active && !nowReduced
            }
    }
}

/// The red pulsing "LIVE" chip shown on a voice bubble while its burst is
/// still streaming in.
struct LiveVoiceBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
            Text(String(localized: "media.voice.live_badge", comment: "Badge on a voice message that is currently streaming in live"))
                .bitchatFont(size: 10, weight: .bold)
                .foregroundColor(.red)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            Capsule().fill(Color.red.opacity(0.15))
        )
        .modifier(PulsingOpacityModifier(active: true))
        .accessibilityLabel(
            String(localized: "media.voice.accessibility.live", comment: "Accessibility label announcing a live incoming voice message")
        )
    }
}
