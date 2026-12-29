//
// CrewMemberSection.swift
// bitchat
//
// Part of the crew as a list: whoever asks for help, or everyone else from
// nearest to farthest.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewMemberSection: View {
    let title: String
    let icon: String
    let iconColor: Color
    var count: Int?
    let members: [CrewRadarScene.Member]
    let color: (CrewRadarScene.Member) -> Color
    let orientation: CrewRadarOrientation
    let now: Date

    @CrewAlertColor private var alertColor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PeopleSectionHeader(icon: icon, iconColor: iconColor, title: title, count: count)
            ThemedCard(padding: 0, spacing: 0) {
                ForEach(members) { member in
                    if member.id != members.first?.id { PeopleRowDivider() }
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
}

private struct CrewMemberRow: View {
    let member: CrewRadarScene.Member
    let color: Color
    let orientation: CrewRadarOrientation
    let now: Date

    @ThemedPalette private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @CrewAlertColor private var alertColor

    /// Only worth the space when the phone may soon be off.
    private static let lowBatteryPercent: UInt8 = 20
    /// A person this far from the pin may be out of sight.
    private static let coarseMeters: UInt16 = 30

    var body: some View {
        HStack(spacing: PeopleRowMetrics.rowSpacing) {
            PeopleRowAvatar(
                label: member.nickname,
                tint: color,
                presence: member.urgentStatus == nil ? .none : .solid(alertColor)
            )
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
                    status
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    whereabouts
                    details
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, PeopleRowMetrics.rowHorizontalPadding)
        .padding(.vertical, PeopleRowMetrics.rowVerticalPadding)
        .accessibilityElement(children: .combine)
    }

    /// The last check-in with its time.
    @ViewBuilder
    private var status: some View {
        if let status = member.pin?.checkIn?.status {
            HStack(spacing: 4) {
                Image(systemName: CrewRadarText.icon(status))
                    .accessibilityHidden(true)
                Text(CrewRadarText.status(status))
                if let sentAt = member.pin?.checkInSentAt {
                    Text(verbatim: "· \(CrewRadarText.timeAgo(sentAt, at: now))")
                }
            }
            .bitchatFont(size: 12)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .foregroundColor(palette.secondary)
        } else {
            Text(CrewRadarText.notCheckedIn)
                .bitchatFont(size: 12)
                .foregroundColor(palette.secondary)
        }
    }

    @ViewBuilder
    private var whereabouts: some View {
        if let position = member.position {
            let distance = CrewRadarText.distance(position.meters, isPrecise: position.isPrecise)
            HStack(spacing: 5) {
                if let degrees = orientation.onScreen(position) {
                    Image(systemName: "arrow.up")
                        .font(.bitchatSystem(size: 12, weight: .bold))
                        .foregroundColor(palette.accent)
                        .rotationEffect(.degrees(degrees))
                        // A right-to-left layout mirrors rotations, but not the world.
                        .environment(\.layoutDirection, .leftToRight)
                        .accessibilityHidden(true)
                }
                Text(verbatim: distance)
                    .bitchatFont(size: 15, weight: .semibold)
                    .foregroundColor(palette.primary)
                    .accessibilityLabel(
                        [distance, position.directionName(heading: orientation.heading)]
                            .compactMap { $0 }
                            .joined(separator: " ")
                    )
            }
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

    /// What makes a member harder to reach: a low battery and, for whoever asks
    /// for help, a pin that is far from exact.
    @ViewBuilder
    private var details: some View {
        let battery = member.pin?.batteryPercent.flatMap { $0 <= Self.lowBatteryPercent ? $0 : nil }
        let accuracy = member.urgentStatus == nil || member.position?.isPrecise == true
            ? nil
            : member.pin?.location.flatMap { $0.accuracyMeters > Self.coarseMeters ? $0.accuracyMeters : nil }
        if battery != nil || accuracy != nil {
            HStack(spacing: 6) {
                if let accuracy {
                    Text(verbatim: CrewRadarText.accuracy(accuracy))
                        .foregroundColor(palette.secondary)
                }
                if let battery {
                    HStack(spacing: 3) {
                        Image(systemName: "battery.25percent")
                        Text(verbatim: CrewRadarText.battery(battery))
                    }
                    .foregroundColor(alertColor)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(CrewRadarText.batteryAccessibilityLabel(battery))
                }
            }
            .bitchatFont(size: 11, weight: .medium)
        }
    }
}
