//
// CrewShareCard.swift
// bitchat
//
// Starts and stops sharing the live location, and says how it goes.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewShareCard: View {
    let share: CrewShare?
    let health: CrewShareHealth
    let blocker: CrewLocationBlocker?
    let isStealthMode: Bool
    let now: Date
    /// Used for a share that starts now.
    @Binding var duration: CrewShareDuration
    let onStart: (CrewShareDuration) -> Void
    let onStop: () -> Void
    let onResolveBlocker: () -> Void

    @ThemedPalette private var palette
    @CrewAlertColor private var alertColor

    var body: some View {
        ThemedCard(padding: 0, spacing: 0) {
            Toggle(isOn: Binding(
                get: { share != nil },
                set: { $0 ? onStart(duration) : onStop() }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(CrewRadarText.shareTitle)
                        .bitchatFont(size: 15, weight: .medium)
                        .foregroundColor(palette.primary)
                    Text(subtitle)
                        .bitchatFont(size: 12)
                        .foregroundColor(hasProblem ? alertColor : palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .tint(palette.locationAccent)
            .modifier(Row())

            if !isStealthMode {
                divider
                durationMenu
                if let blocker {
                    divider
                    notice(blocker)
                }
            }
        }
        .disabled(isStealthMode)
    }

    private var hasProblem: Bool { share != nil && CrewRadarText.isProblem(health) }

    private var subtitle: String {
        if isStealthMode { return CrewRadarText.stealthDisabled }
        return share == nil ? CrewRadarText.shareNote : CrewRadarText.shareStatus(health)
    }

    private var divider: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(height: 1)
            .padding(.leading, 14)
    }

    /// How long to share, or the time left. Another duration counts from now.
    private var durationMenu: some View {
        Menu {
            ForEach(CrewShareDuration.allCases) { option in
                Button(CrewRadarText.durationLabel(option)) {
                    duration = option
                    if share != nil { onStart(option) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(CrewRadarText.duration)
                    .foregroundColor(palette.primary)
                Spacer(minLength: 8)
                Text(share.map { CrewRadarText.timeLeft(of: $0, at: now) } ?? CrewRadarText.durationLabel(duration))
                    .foregroundColor(palette.secondary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.bitchatSystem(size: 11, weight: .medium))
                    .foregroundColor(palette.secondary)
                    .accessibilityHidden(true)
            }
            .bitchatFont(size: 15)
            .modifier(Row())
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private func notice(_ blocker: CrewLocationBlocker) -> some View {
        HStack(spacing: 8) {
            Text(blocker.message)
                .bitchatFont(size: 13)
                .foregroundColor(share == nil ? palette.secondary : alertColor)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(blocker.action, action: onResolveBlocker)
                .buttonStyle(.plain)
                .bitchatFont(size: 15, weight: .medium)
                .foregroundColor(palette.accent)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
        }
        .modifier(Row())
    }

    private struct Row: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }
}
