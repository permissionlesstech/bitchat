//
// CrewAlertViews.swift
// bitchat
//
// A call for help: its color, and a bar in the group chat that opens the crew
// radar.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// The red of a call for help, readable as text on a card in every theme.
@propertyWrapper
struct CrewAlertColor: DynamicProperty {
    @Environment(\.colorScheme) private var colorScheme

    var wrappedValue: Color {
        colorScheme == .dark
            ? Color(red: 1.0, green: 0.45, blue: 0.42)
            : Color(red: 0.75, green: 0.06, blue: 0.06)
    }

    /// Below white text.
    static let fill = Color(red: 0.80, green: 0.10, blue: 0.10)
}

/// The first member who asks for help, and how many more there are.
struct CrewAlertBar: View {
    let group: BitchatGroup
    let ownFingerprint: String
    let radarStore: CrewRadarStore
    let onOpen: () -> Void

    var body: some View {
        let urgent = radarStore.urgentPins(for: group, excluding: ownFingerprint)
        if let first = urgent.first, let status = first.urgentStatus {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(systemName: CrewRadarText.icon(status))
                        .accessibilityHidden(true)
                    Text(verbatim: CrewRadarText.alert(status, nickname: first.nickname))
                        .lineLimit(2)
                    if urgent.count > 1 {
                        Text(verbatim: "+\(urgent.count - 1)")
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .flipsForRightToLeftLayoutDirection(true)
                        .accessibilityHidden(true)
                }
                .bitchatFont(size: 14, weight: .semibold)
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(CrewAlertColor.fill)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(CrewRadarText.title)
        }
    }
}

extension CrewMemberPin {
    /// From whichever arrived last.
    var batteryPercent: UInt8? {
        let isCheckInNewer = (checkInSentAt ?? .distantPast) > (locationSentAt ?? .distantPast)
        return isCheckInNewer
            ? checkIn?.batteryPercent ?? location?.batteryPercent
            : location?.batteryPercent ?? checkIn?.batteryPercent
    }
}
