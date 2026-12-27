//
// CrewAlertViews.swift
// bitchat
//
// A member who asks for help: a card on top of the crew radar, and a bar in the
// group chat that opens it.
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

/// Points toward a member. Decorative: the texts beside it say the same.
struct CrewDirectionArrow: View {
    let degrees: Double
    let size: CGFloat

    var body: some View {
        Image(systemName: "arrow.up")
            .font(.bitchatSystem(size: size, weight: .bold))
            .rotationEffect(.degrees(degrees))
            // A right-to-left layout mirrors rotations, but not the world.
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
    }
}

struct CrewBatteryLabel: View {
    let percent: UInt8

    @ThemedPalette private var palette

    private var isLow: Bool { percent <= 20 }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: isLow ? "battery.25percent" : "battery.75percent")
            Text(verbatim: CrewRadarText.battery(percent))
        }
        .bitchatFont(size: 11)
        .foregroundColor(isLow ? .orange : palette.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(CrewRadarText.batteryAccessibilityLabel(percent))
    }
}

struct CrewAlertCard: View {
    let member: CrewRadarScene.Member
    let status: CrewCheckInStatus
    let isMeasuredFromUs: Bool
    let orientation: CrewRadarOrientation
    /// Why there is no direction to someone who shares a location.
    let missingPosition: String?
    let now: Date

    @ThemedPalette private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @CrewAlertColor private var alertColor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                PeopleRowAvatar(label: member.nickname, tint: alertColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: CrewRadarText.alert(status, nickname: member.nickname))
                        .bitchatFont(size: 17, weight: .bold)
                        .foregroundColor(alertColor)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        if let sentAt = member.pin?.checkInSentAt {
                            Text(verbatim: CrewRadarText.timeAgo(sentAt, at: now))
                                .bitchatFont(size: 12)
                                .foregroundColor(palette.secondary)
                        }
                        if let battery = member.pin?.batteryPercent {
                            CrewBatteryLabel(percent: battery)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            if let position = member.position, isMeasuredFromUs {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    HStack(spacing: 10) {
                        if let degrees = orientation.onScreen(position) {
                            CrewDirectionArrow(degrees: degrees, size: 26)
                        }
                        Text(verbatim: whereabouts(position))
                            .bitchatFont(size: 18, weight: .semibold)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let accuracy = member.pin?.location?.accuracyMeters, !position.isPrecise {
                        Text(verbatim: CrewRadarText.accuracy(accuracy))
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                    }
                }
                .foregroundColor(palette.primary)
            } else {
                Text(verbatim: member.pin?.location == nil ? CrewRadarText.noPin : missingPosition ?? CrewRadarText.isSharing)
                    .bitchatFont(size: 13)
                    .foregroundColor(palette.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alertColor.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .stroke(alertColor.opacity(0.5), lineWidth: 1.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func whereabouts(_ position: CrewRadarPosition) -> String {
        let distance = CrewRadarText.distance(position.meters, isPrecise: position.isPrecise)
        return position.directionName(heading: orientation.heading).map { "\(distance) \($0)" } ?? distance
    }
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
