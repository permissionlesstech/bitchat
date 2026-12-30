//
// BridgePeopleList.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// The people-sheet section for participants visible across the mesh bridge:
/// same place, beyond radio range. Display-only in v1 — bridged identities
/// are per-cell rendezvous keys with no DM route yet.
struct BridgePeopleList: View {
    @Environment(\.appViewServices) private var viewServices
    @ThemedPalette private var palette
    var searchQuery: String = ""

    private var bridgeService: BridgeService { viewServices.bridgeService }

    private enum Strings {
        static let sectionTitle = String(localized: "bridge_people.section_title", defaultValue: "across the bridge", comment: "Section header in the people sheet for participants reachable via the mesh bridge")
        static let rowHint = String(localized: "bridge_people.accessibility.row_hint", defaultValue: "In your area, connected through the bridge", comment: "Accessibility hint for a person listed in the bridge section of the people sheet")
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        // Not gated on the toggle: bridged people arrive over passive radio
        // (a serving neighbor's carriers) even while this device's own
        // bridge is off — whoever is visible in the timeline belongs in the
        // sheet.
        let participants = trimmedQuery.isEmpty
            ? bridgeService.bridgedParticipants
            : bridgeService.bridgedParticipants.filter {
                $0.displayName.localizedCaseInsensitiveContains(trimmedQuery)
            }

        if !participants.isEmpty {
            let lastID = participants.last?.id
            VStack(alignment: .leading, spacing: 8) {
                PeopleSectionHeader(
                    icon: "network",
                    iconColor: Color.cyan.opacity(0.9),
                    title: Strings.sectionTitle,
                    count: participants.count
                )

                ThemedLazyCard {
                    ForEach(participants) { person in
                        let (base, suffix) = person.displayName.splitSuffix()
                        HStack(spacing: PeopleRowMetrics.rowSpacing) {
                            PeopleRowAvatar(
                                label: base.isEmpty ? person.displayName : base,
                                tint: Color.cyan,
                                presence: .ring(Color.cyan)
                            )

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 0) {
                                    Text(base)
                                        .bitchatFont(size: 15, weight: .semibold)
                                        .foregroundColor(palette.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if !suffix.isEmpty {
                                        Text(suffix)
                                            .bitchatFont(size: 13)
                                            .foregroundColor(palette.secondary)
                                            .lineLimit(1)
                                    }
                                }

                                HStack(spacing: 4) {
                                    Image(systemName: "network")
                                        .font(.bitchatSystem(size: 11, weight: .medium))
                                        .foregroundColor(Color.cyan.opacity(0.9))
                                    Text(verbatim: Strings.sectionTitle)
                                        .bitchatFont(size: 12)
                                        .foregroundColor(palette.secondary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, PeopleRowMetrics.rowHorizontalPadding)
                        .padding(.vertical, PeopleRowMetrics.rowVerticalPadding)
                        .frame(minHeight: PeopleRowMetrics.minRowHeight)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(Strings.rowHint)

                        if person.id != lastID {
                            PeopleRowDivider()
                        }
                    }
                }
            }
        }
    }
}
