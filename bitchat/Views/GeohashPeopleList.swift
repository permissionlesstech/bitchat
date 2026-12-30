import SwiftUI

struct GeohashPeopleList: View, Equatable {
    @Environment(PeerListModel.self) private var peerListModel
    @ThemedPalette private var palette
    let onTapPerson: () -> Void
    var searchQuery: String = ""
    @Environment(\.colorScheme) var colorScheme
    @State private var orderedIDs: [String] = []

    /// The tap action always reveals the DM pane and can't be compared, so
    /// equality compares only the filter query. Treating equal queries as
    /// equal lets SwiftUI skip this list when the presenting view re-renders
    /// for models the list doesn't read (message batches, chrome, verification);
    /// roster changes still arrive through the observed PeerListModel.
    nonisolated static func == (lhs: GeohashPeopleList, rhs: GeohashPeopleList) -> Bool {
        lhs.searchQuery == rhs.searchQuery
    }

    private enum Strings {
        static let noneNearby = String(localized: "geohash_people.none_nearby")
        static let emptyHint = String(
            localized: "geohash_people.empty.hint",
            defaultValue: "People active in this place will appear here.",
            comment: "Helper subtitle shown when nobody is active in a location channel"
        )
        static let nearbyHeader = String(localized: "geohash_people.state.nearby", comment: "Section header for people physically inside the location channel")
        static let teleportedHeader = String(localized: "geohash_people.state.teleported", comment: "Section header for people who joined the location channel from elsewhere")
        static let directMessage = String(localized: "content.actions.direct_message", comment: "Action that opens a private chat with the person")
        static let unblock = String(localized: "geohash_people.action.unblock")
        static let block = String(localized: "geohash_people.action.block")
        static let unblockText = String(localized: "geohash_people.action.unblock", comment: "Context menu action to unblock a person")
        static let blockText = String(localized: "geohash_people.action.block", comment: "Context menu action to block a person")
        static let teleported = String(localized: "geohash_people.state.teleported", comment: "State label for someone who joined the location channel from elsewhere")
        static let nearby = String(localized: "geohash_people.state.nearby", comment: "State label for someone physically in the location channel's area")
        static let blockedState = String(localized: "mesh_peers.state.blocked", comment: "State label for a blocked peer")
        static let youState = String(localized: "geohash_people.state.you", comment: "State label marking your own row in the people list")
        static let openDMHint = String(localized: "mesh_peers.accessibility.open_dm_hint", comment: "Accessibility hint on a peer row explaining activation opens a private chat")
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let people = peerListModel.geohashPeople
        let currentIDs = people.map(\.id)
        let personByID = Dictionary(people.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let displayed = PeopleListOrdering.stableOrder(previous: orderedIDs, current: currentIDs)
            .compactMap { personByID[$0] }
        let filtered = trimmedQuery.isEmpty
            ? displayed
            : displayed.filter { $0.displayName.localizedCaseInsensitiveContains(trimmedQuery) }
        let nearbyRows = filtered.filter { !$0.isTeleported }
        let teleportedRows = filtered.filter(\.isTeleported)

        Group {
            if people.isEmpty {
                if trimmedQuery.isEmpty {
                    PeopleEmptyCard(
                        icon: "mappin.and.ellipse",
                        tint: palette.locationAccent,
                        title: Strings.noneNearby,
                        subtitle: Strings.emptyHint
                    )
                }
            } else if !nearbyRows.isEmpty || !teleportedRows.isEmpty {
                VStack(alignment: .leading, spacing: 18) {
                    if !nearbyRows.isEmpty {
                        peopleSection(
                            icon: "mappin.and.ellipse",
                            iconColor: palette.locationAccent,
                            title: Strings.nearbyHeader,
                            rows: nearbyRows
                        )
                    }

                    if !teleportedRows.isEmpty {
                        peopleSection(
                            icon: "face.dashed",
                            iconColor: palette.accentBlue,
                            title: Strings.teleportedHeader,
                            rows: teleportedRows
                        )
                    }
                }
            }
        }
        // Seed and update order outside result builder
        .onAppear {
            // The roster republishes only when membership or names
            // change, so its recency order can be stale. Rebuild once so
            // the sheet opens with the most recently active people first.
            peerListModel.refreshGeohashNow()
            orderedIDs = PeopleListOrdering.stableOrder(
                previous: [],
                current: peerListModel.geohashPeople.map(\.id)
            )
        }
        .onChange(of: currentIDs) { _, ids in
            let newOrder = PeopleListOrdering.stableOrder(previous: orderedIDs, current: ids)
            if newOrder != orderedIDs { orderedIDs = newOrder }
        }
    }

    private func peopleSection(
        icon: String,
        iconColor: Color,
        title: String,
        rows: [GeohashPersonRow]
    ) -> some View {
        let lastID = rows.last?.id
        return VStack(alignment: .leading, spacing: 8) {
            PeopleSectionHeader(
                icon: icon,
                iconColor: iconColor,
                title: title,
                count: rows.count
            )

            // Lazy: a busy room has hundreds of rows, each with a context
            // menu and accessibility actions; only the visible ones are built.
            ThemedLazyCard {
                ForEach(rows) { person in
                    personRow(for: person)
                    if person.id != lastID {
                        PeopleRowDivider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func personRow(for person: GeohashPersonRow) -> some View {
        let (base, suffix) = person.displayName.splitSuffix()
        let assignedColor = peerListModel.colorForGeohashPerson(id: person.id, isDark: colorScheme == .dark)
        let avatarTint: Color = person.isMe ? .orange : assignedColor
        let statusIcon = person.isTeleported ? "face.dashed" : "mappin.and.ellipse"
        let statusText = person.isTeleported ? Strings.teleported : Strings.nearby
        let statusColor = person.isTeleported ? palette.accentBlue : palette.locationAccent

        Button {
            if !person.isMe {
                peerListModel.openGeohashDirectMessage(with: person.id)
                onTapPerson()
            }
        } label: {
            HStack(spacing: PeopleRowMetrics.rowSpacing) {
                PeopleRowAvatar(
                    label: base.isEmpty ? person.displayName : base,
                    tint: avatarTint,
                    presence: presenceDot(for: person)
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        HStack(spacing: 0) {
                            Text(base)
                                .bitchatFont(size: 15, weight: person.isMe ? .bold : .semibold)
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

                        if person.isMe {
                            PeopleTagPill(text: Strings.youState, tint: .orange)
                        } else if person.isBlocked {
                            PeopleTagPill(text: Strings.blockedState, tint: palette.alertRed)
                        }
                    }

                    HStack(spacing: 4) {
                        Image(systemName: statusIcon)
                            .font(.bitchatSystem(size: 11, weight: .medium))
                            .foregroundColor(statusColor)
                        Text(verbatim: statusText)
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if !person.isMe {
                    Image(systemName: "chevron.right")
                        .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                        .flipsForRightToLeftLayoutDirection(true)
                        .foregroundColor(palette.secondary.opacity(0.6))
                }
            }
            .padding(.horizontal, PeopleRowMetrics.rowHorizontalPadding)
            .padding(.vertical, PeopleRowMetrics.rowVerticalPadding)
            .frame(minHeight: PeopleRowMetrics.minRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(person.isMe)
        .contextMenu {
            if !person.isMe {
                Button {
                    peerListModel.openGeohashDirectMessage(with: person.id)
                    onTapPerson()
                } label: {
                    Label(Strings.directMessage, systemImage: "bubble.left")
                }

                Divider()

                if person.isBlocked {
                    Button {
                        peerListModel.unblockGeohashUser(
                            pubkeyHexLowercased: person.id,
                            displayName: person.displayName
                        )
                    } label: {
                        Label(Strings.unblock, systemImage: "hand.raised.slash")
                    }
                } else {
                    Button(role: .destructive) {
                        peerListModel.blockGeohashUser(
                            pubkeyHexLowercased: person.id,
                            displayName: person.displayName
                        )
                    } label: {
                        Label(Strings.block, systemImage: "nosign")
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription(for: person))
        .accessibilityAddTraits(person.isMe ? [] : .isButton)
        .accessibilityHint(person.isMe ? "" : Strings.openDMHint)
        .accessibilityActions {
            if !person.isMe {
                Button(Strings.directMessage) {
                    peerListModel.openGeohashDirectMessage(with: person.id)
                    onTapPerson()
                }
                Button(person.isBlocked ? Strings.unblockText : Strings.blockText) {
                    if person.isBlocked {
                        peerListModel.unblockGeohashUser(
                            pubkeyHexLowercased: person.id,
                            displayName: person.displayName
                        )
                    } else {
                        peerListModel.blockGeohashUser(
                            pubkeyHexLowercased: person.id,
                            displayName: person.displayName
                        )
                    }
                }
            }
        }
    }

    private func presenceDot(for person: GeohashPersonRow) -> PeoplePresenceDot {
        if person.isMe { return .solid(.orange) }
        if person.isBlocked { return .solid(palette.alertRed) }
        return person.isTeleported ? .ring(palette.accentBlue) : .solid(palette.locationAccent)
    }

    /// One spoken sentence per row: name, presence type, and block state.
    private func accessibilityDescription(for person: GeohashPersonRow) -> String {
        var parts: [String] = [person.displayName]
        if person.isMe { parts.append(Strings.youState) }
        parts.append(person.isTeleported ? Strings.teleported : Strings.nearby)
        if person.isBlocked { parts.append(Strings.blockedState) }
        return parts.joined(separator: ", ")
    }
}
