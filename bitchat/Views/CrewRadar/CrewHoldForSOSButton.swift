//
// CrewHoldForSOSButton.swift
// bitchat
//
// Sends SOS once it is held for a moment: quick, but not by accident.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewHoldForSOSButton: View {
    /// Held long enough.
    let onHold: () -> Void
    /// Activated without holding, by VoiceOver, Switch Control or a keyboard.
    /// There is no hold to protect from a mistake, so ask first.
    let onActivate: () -> Void

    static let holdSeconds: TimeInterval = 1.5

    @ThemedPalette private var palette
    @State private var isHolding = false
    @State private var ticks = 0
    @State private var sentCount = 0

    var body: some View {
        Label(CrewRadarText.holdForSOS, systemImage: CrewRadarText.icon(.sos))
            .bitchatFont(size: 16, weight: .bold)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background {
                GeometryReader { proxy in
                    Color.black.opacity(0.28)
                        .frame(width: isHolding ? proxy.size.width : 0)
                        // Shows the time. The gesture measures it, so a changed
                        // or missing animation never sends early.
                        .animation(isHolding ? .linear(duration: Self.holdSeconds) : .easeOut(duration: 0.2), value: isHolding)
                }
            }
            .background(CrewAlertColor.fill)
            .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: Self.holdSeconds, maximumDistance: 60) {
                isHolding = false
                sentCount += 1
                onHold()
            } onPressingChanged: { isPressing in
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
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, onActivate)
    }
}
