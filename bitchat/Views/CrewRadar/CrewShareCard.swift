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
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { share != nil },
                set: { $0 ? onStart(duration) : onStop() }
            )) {
                if share != nil {
                    status
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(CrewRadarText.shareTitle)
                            .bitchatFont(size: 15, weight: .semibold)
                            .foregroundColor(palette.primary)
                        Text(isStealthMode ? CrewRadarText.stealthDisabled : CrewRadarText.shareInterval)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    }
                }
            }
            .toggleStyle(.switch)
            .tint(palette.locationAccent)
            .accessibilityLabel(CrewRadarText.shareTitle)

            if let share {
                durationMenu(for: share)
            } else if !isStealthMode {
                Picker(CrewRadarText.shareTitle, selection: $duration) {
                    ForEach(CrewShareDuration.allCases) { option in
                        Text(CrewRadarText.durationLabel(option)).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(CrewRadarText.shareNote)
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let blocker, !isStealthMode {
                HStack(spacing: 8) {
                    Text(blocker.message)
                        .bitchatFont(size: 12)
                        .foregroundColor(share == nil ? palette.secondary : alertColor)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(blocker.action, action: onResolveBlocker)
                        .buttonStyle(.plain)
                        .bitchatFont(size: 13, weight: .semibold)
                        .foregroundColor(palette.accent)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                }
            }
        }
        .disabled(isStealthMode)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(share == nil ? palette.cardBackground : tint.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .stroke(share == nil ? palette.cardBorder : tint.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
    }

    private var tint: Color {
        CrewRadarText.isProblem(health) ? alertColor : palette.locationAccent
    }

    private var status: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(tint)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            Text(CrewRadarText.shareStatus(health))
                .bitchatFont(size: 15, weight: .semibold)
                .foregroundColor(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The time left. Another duration counts from now.
    private func durationMenu(for share: CrewShare) -> some View {
        Menu {
            ForEach(CrewShareDuration.allCases) { option in
                Button(CrewRadarText.durationLabel(option)) {
                    duration = option
                    onStart(option)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(CrewRadarText.timeLeft(of: share, at: now))
                    .bitchatFont(size: 13, weight: .medium)
                Image(systemName: "chevron.down")
                    .font(.bitchatSystem(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundColor(palette.primary)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}
