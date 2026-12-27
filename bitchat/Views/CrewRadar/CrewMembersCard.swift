//
// CrewMembersCard.swift
// bitchat
//
// The crew: our own status with the check-in buttons, then everyone else, who
// asks for help first and then from nearest to farthest.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewMembersCard: View {
    let scene: CrewRadarScene
    let orientation: CrewRadarOrientation
    let crewName: String
    let ownNickname: String
    let ownColor: Color
    let color: (CrewRadarScene.Member) -> Color
    /// The accuracy of our own position, while it is known.
    let ownAccuracyMeters: UInt16?
    let isSharing: Bool
    /// Help was asked for without a location, which the crew would need.
    let offersShare: Bool
    let hasCheckInFailed: Bool
    let now: Date
    let onCheckIn: (CrewCheckInStatus) -> Void
    let onHoldSOS: () -> Void
    let onStartShare: () -> Void

    @ThemedPalette private var palette
    @CrewAlertColor private var alertColor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ThemedSectionLabel(text: CrewRadarText.crew.uppercased())
            ThemedCard(padding: 0, spacing: 0) {
                ownStatus
                    .padding(14)
                ForEach(scene.members) { member in
                    PeopleRowDivider()
                    CrewMemberRow(
                        member: member,
                        color: member.urgentStatus == nil ? color(member) : alertColor,
                        orientation: orientation,
                        now: now
                    )
                }
            }
        }
    }

    private var ownStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                PeopleRowAvatar(label: ownNickname, tint: ownColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(CrewRadarText.you)
                        .bitchatFont(size: 15, weight: .semibold)
                        .foregroundColor(palette.primary)
                    CrewStatusLabel(pin: scene.ownPin, now: now)
                }
                Spacer(minLength: 4)
                if let ownAccuracyMeters {
                    Text(verbatim: CrewRadarText.accuracy(ownAccuracyMeters))
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                }
            }
            .accessibilityElement(children: .combine)

            let columns = Array(
                repeating: GridItem(.flexible(), spacing: 8),
                count: dynamicTypeSize.isAccessibilitySize ? 2 : 4
            )
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach([CrewCheckInStatus.safe, .moving, .atMeetup, .needHelp]) { status in
                    CrewCheckInButton(
                        status: status,
                        isSelected: scene.ownPin?.checkIn?.status == status,
                        action: { onCheckIn(status) }
                    )
                }
            }

            CrewHoldForSOSButton(onHold: onHoldSOS, onActivate: { onCheckIn(.sos) })

            if hasCheckInFailed {
                Text(CrewRadarText.checkInFailed)
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(alertColor)
            } else if offersShare {
                offer
            } else {
                Text(CrewRadarText.checkInHint(withLocation: isSharing))
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var offer: some View {
        HStack(alignment: .center, spacing: 10) {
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
                    .background(palette.accent)
                    .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
            }
            .buttonStyle(.plain)
        }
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
            VStack(spacing: 4) {
                Image(systemName: CrewRadarText.icon(status))
                    .font(.bitchatSystem(size: 18, weight: .medium))
                    // A checkmark symbol would make VoiceOver say "selected".
                    .accessibilityHidden(true)
                Text(CrewRadarText.status(status))
                    .bitchatFont(size: 11, weight: .semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundColor(isSelected || status.isUrgent ? tint : palette.primary)
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(isSelected ? tint.opacity(0.18) : palette.secondary.opacity(0.1))
            .overlay(
                RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous)
                    .stroke(isSelected ? tint : .clear, lineWidth: 1.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(CrewRadarText.status(status))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The last check-in with its time.
private struct CrewStatusLabel: View {
    let pin: CrewMemberPin?
    let now: Date

    @ThemedPalette private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @CrewAlertColor private var alertColor

    var body: some View {
        if let pin, let status = pin.checkIn?.status {
            HStack(spacing: 4) {
                Image(systemName: CrewRadarText.icon(status))
                    .accessibilityHidden(true)
                Text(CrewRadarText.status(status))
                    .fontWeight(status.isUrgent ? .semibold : .regular)
                if let sentAt = pin.checkInSentAt {
                    Text(verbatim: "· \(CrewRadarText.timeAgo(sentAt, at: now))")
                        .foregroundColor(palette.secondary)
                }
            }
            .bitchatFont(size: 12)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .foregroundColor(status.isUrgent ? alertColor : palette.primary)
        } else {
            Text(CrewRadarText.notCheckedIn)
                .bitchatFont(size: 12)
                .foregroundColor(palette.secondary)
        }
    }
}

private struct CrewMemberRow: View {
    let member: CrewRadarScene.Member
    let color: Color
    let orientation: CrewRadarOrientation
    let now: Date

    @ThemedPalette private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            PeopleRowAvatar(label: member.nickname, tint: color)
                .accessibilityHidden(true)
            // Very large text needs the whole width: distance below the status.
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 4))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: member.nickname)
                        .bitchatFont(size: 15, weight: .semibold)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)
                    CrewStatusLabel(pin: member.pin, now: now)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    whereabouts
                    if let battery = member.pin?.batteryPercent {
                        CrewBatteryLabel(percent: battery)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var whereabouts: some View {
        if let position = member.position {
            let distance = CrewRadarText.distance(position.meters, isPrecise: position.isPrecise)
            HStack(spacing: 5) {
                if let degrees = orientation.onScreen(position) {
                    CrewDirectionArrow(degrees: degrees, size: 13)
                }
                Text(verbatim: distance)
                    .bitchatFont(size: 15, weight: .semibold)
                    .accessibilityLabel(
                        [distance, position.directionName(heading: orientation.heading)]
                            .compactMap { $0 }
                            .joined(separator: " ")
                    )
            }
            .foregroundColor(palette.primary)
        } else {
            Text(
                member.isCenter
                    ? CrewRadarText.isCenter
                    : member.pin?.location == nil ? CrewRadarText.noPin : CrewRadarText.isSharing
            )
            .bitchatFont(size: 12)
            .foregroundColor(palette.secondary)
        }
    }
}
