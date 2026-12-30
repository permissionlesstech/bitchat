import SwiftUI
import BitFoundation

struct MeshPeerList: View {
    @Environment(PeerListModel.self) private var peerListModel
    @ThemedPalette private var palette
    let onTapPeer: (PeerID) -> Void
    let onShowFingerprint: (PeerID) -> Void
    /// Optional so existing call sites (and previews/tests) keep compiling;
    /// when absent the block/unblock context-menu entry is hidden.
    var onToggleBlock: ((MeshPeerRow) -> Void)? = nil
    var searchQuery: String = ""
    @Environment(\.colorScheme) var colorScheme

    @State private var orderedIDs: [String] = []

    private enum Strings {
        static let noneNearby = String(localized: "geohash_people.none_nearby")
        static let emptyHint = String(localized: "content.empty.no_peers_nearby")
        static let newMessagesTooltip = String(localized: "mesh_peers.tooltip.new_messages", comment: "Tooltip for the unread messages indicator")
        static let connected = String(localized: "content.accessibility.connected_mesh", comment: "Accessibility label for mesh-connected peer indicator")
        static let reachable = String(localized: "content.accessibility.reachable_mesh", comment: "Accessibility label for mesh-reachable peer indicator")
        static let nostr = String(localized: "content.accessibility.available_nostr", comment: "Accessibility label for Nostr-available peer indicator")
        static let offline = String(localized: "mesh_peers.state.offline", comment: "State label for a peer that is not currently reachable")
        static let unread = String(localized: "mesh_peers.state.unread", comment: "State label for a peer with unread private messages")
        static let blocked = String(localized: "mesh_peers.state.blocked", comment: "State label for a blocked peer")
        static let vouched = String(localized: "mesh_peers.state.vouched", comment: "State label for a peer vouched for by someone the user verified")
        static let vouchedTooltip = String(localized: "mesh_peers.tooltip.vouched", comment: "Tooltip for the vouched (unfilled seal) badge next to a peer")
        static let showFingerprint = String(localized: "mesh_peers.action.fingerprint", comment: "Context menu action that shows a peer's fingerprint/verification screen")
        static let openDMHint = String(localized: "mesh_peers.accessibility.open_dm_hint", comment: "Accessibility hint on a peer row explaining activation opens a private chat")
        static let directMessage = String(localized: "content.actions.direct_message", comment: "Action that opens a private chat with the person")
        static let block = String(localized: "geohash_people.action.block", comment: "Context menu action to block a person")
        static let unblock = String(localized: "geohash_people.action.unblock", comment: "Context menu action to unblock a person")
        static let you = String(localized: "geohash_people.state.you", comment: "State label marking your own row in the people list")
        static let transportBluetooth = String(localized: "groups.transport.mesh", defaultValue: "Bluetooth", comment: "Short transport label for direct Bluetooth mesh connection")
        static let transportRelayed = String(localized: "inbox.status.mesh_relayed", defaultValue: "Reachable on mesh", comment: "Short transport label for multi-hop relayed mesh connection")
        static let transportNostr = String(localized: "groups.transport.nostr", defaultValue: "Nostr", comment: "Short transport label for Nostr reachability")
        static let verifiedShort = String(localized: "encryption.status.verified", comment: "Short trust label for a verified mesh peer")
        static let encryptedShort = String(localized: "encryption.status.secured", comment: "Short encryption label for an encrypted mesh peer")
        static let securingShort = String(localized: "encryption.status.establishing", comment: "Short encryption label while a Noise handshake is in progress")
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let currentIDs = peerListModel.meshRows.map(\.id)
        let rowByID = Dictionary(peerListModel.meshRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedPeers: [MeshPeerRow] = PeopleListOrdering.stableOrder(previous: orderedIDs, current: currentIDs)
            .compactMap { rowByID[$0] }
        let peers: [MeshPeerRow] = trimmedQuery.isEmpty
            ? orderedPeers
            : orderedPeers.filter { $0.displayName.localizedCaseInsensitiveContains(trimmedQuery) }

        Group {
            if peerListModel.meshRows.isEmpty {
                if trimmedQuery.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        PeopleSectionHeader(
                            icon: "antenna.radiowaves.left.and.right",
                            iconColor: palette.accentBlue,
                            title: "#mesh"
                        )
                        PeopleEmptyCard(
                            icon: "antenna.radiowaves.left.and.right",
                            tint: palette.accentBlue,
                            title: Strings.noneNearby,
                            subtitle: Strings.emptyHint
                        )
                    }
                }
            } else if !peers.isEmpty {
                let peerCount = peers.filter { !$0.isMe }.count
                let lastID = peers.last?.id

                VStack(alignment: .leading, spacing: 8) {
                    PeopleSectionHeader(
                        icon: "antenna.radiowaves.left.and.right",
                        iconColor: palette.accentBlue,
                        title: "#mesh",
                        count: peerCount > 0 ? peerCount : nil
                    )

                    ThemedLazyCard {
                        ForEach(peers) { peer in
                            meshRow(for: peer)
                            if peer.id != lastID {
                                PeopleRowDivider()
                            }
                        }
                    }
                }
            }
        }
        // Seed and update order outside result builder
        .onAppear {
            orderedIDs = currentIDs
        }
        .onChange(of: currentIDs) { _, ids in
            let newOrder = PeopleListOrdering.stableOrder(previous: orderedIDs, current: ids)
            if newOrder != orderedIDs { orderedIDs = newOrder }
        }
    }

    @ViewBuilder
    private func meshRow(for peer: MeshPeerRow) -> some View {
        let isMe = peer.isMe
        let (base, suffix) = peer.displayName.splitSuffix()
        let assigned = peerListModel.colorForMeshPeer(id: peer.peerID, isDark: colorScheme == .dark)
        let avatarTint = isMe ? Color.orange : assigned
        let isVerified = !isMe && (peer.encryptionStatus == .noiseVerified || (!peer.isConnected && peer.showsVerifiedBadgeWhenOffline))

        HStack(spacing: 6) {
            Button {
                if !isMe {
                    onTapPeer(peer.peerID)
                }
            } label: {
                HStack(spacing: PeopleRowMetrics.rowSpacing) {
                    PeopleRowAvatar(
                        label: base.isEmpty ? peer.displayName : base,
                        tint: avatarTint,
                        presence: presenceDot(for: peer)
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            HStack(spacing: 0) {
                                Text(base)
                                    .bitchatFont(size: 15, weight: peer.hasUnread ? .bold : .semibold)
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

                            if isMe {
                                PeopleTagPill(text: Strings.you, tint: .orange)
                            } else if peer.isBlocked {
                                PeopleTagPill(text: Strings.blocked, tint: palette.alertRed)
                            } else if isVerified {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.bitchatSystem(size: 13))
                                    .foregroundColor(.green)
                                    .help(Strings.verifiedShort)
                            } else if peer.showsVouchedBadge {
                                Image(systemName: "checkmark.seal")
                                    .font(.bitchatSystem(size: 13))
                                    .foregroundColor(palette.accentBlue)
                                    .help(Strings.vouchedTooltip)
                            }
                        }

                        subtitleView(for: peer, isVerified: isVerified)
                    }

                    Spacer(minLength: 4)

                    if peer.hasUnread {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 8, height: 8)
                            .help(Strings.newMessagesTooltip)
                    }
                }
                .padding(.leading, PeopleRowMetrics.rowHorizontalPadding)
                .padding(.trailing, isMe ? PeopleRowMetrics.rowHorizontalPadding : 4)
                .padding(.vertical, PeopleRowMetrics.rowVerticalPadding)
                .frame(minHeight: PeopleRowMetrics.minRowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isMe)

            if !isMe {
                Button {
                    onShowFingerprint(peer.peerID)
                } label: {
                    Image(systemName: "info.circle")
                        .font(.bitchatSystem(size: 16, weight: .medium))
                        .foregroundColor(palette.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Strings.showFingerprint)
                .accessibilityLabel(Strings.showFingerprint)
                .accessibilityIdentifier("bitchat.peers.mesh_info.\(peer.peerID.id)")

                Image(systemName: "chevron.right")
                    .font(.bitchatSystem(size: ChromeMetrics.rowChevronSize, weight: .semibold))
                    .flipsForRightToLeftLayoutDirection(true)
                    .foregroundColor(palette.secondary.opacity(0.6))
                    .padding(.trailing, PeopleRowMetrics.rowHorizontalPadding)
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            if !isMe {
                Button {
                    onTapPeer(peer.peerID)
                } label: {
                    Label(Strings.directMessage, systemImage: "bubble.left")
                }
                Button {
                    onShowFingerprint(peer.peerID)
                } label: {
                    Label(Strings.showFingerprint, systemImage: "checkmark.shield")
                }
                if let onToggleBlock {
                    Divider()
                    if peer.isBlocked {
                        Button {
                            onToggleBlock(peer)
                        } label: {
                            Label(Strings.unblock, systemImage: "hand.raised.slash")
                        }
                    } else {
                        Button(role: .destructive) {
                            onToggleBlock(peer)
                        } label: {
                            Label(Strings.block, systemImage: "nosign")
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription(for: peer))
        .accessibilityIdentifier("bitchat.peers.mesh_row.\(peer.peerID.id)")
        .accessibilityAddTraits(isMe ? [] : .isButton)
        .accessibilityHint(isMe ? "" : Strings.openDMHint)
        .accessibilityActions {
            if !isMe {
                Button(Strings.directMessage) {
                    onTapPeer(peer.peerID)
                }
                Button(Strings.showFingerprint) {
                    onShowFingerprint(peer.peerID)
                }
                if let onToggleBlock {
                    Button(peer.isBlocked ? Strings.unblock : Strings.block) {
                        onToggleBlock(peer)
                    }
                }
            }
        }
    }

    private func presenceDot(for peer: MeshPeerRow) -> PeoplePresenceDot {
        if peer.isMe { return .solid(.orange) }
        if peer.isBlocked { return .solid(palette.alertRed) }
        if peer.isConnected { return .solid(palette.accentBlue) }
        if peer.isReachable { return .ring(palette.accentBlue) }
        if peer.isNostrAvailable { return .solid(.purple) }
        return .none
    }

    @ViewBuilder
    private func subtitleView(for peer: MeshPeerRow, isVerified: Bool) -> some View {
        let transport = transportPresentation(for: peer)
        let trustDetail = trustDetailLabel(for: peer, isVerified: isVerified)

        HStack(spacing: 4) {
            Image(systemName: transport.icon)
                .font(.bitchatSystem(size: 11, weight: .medium))
                .foregroundColor(transport.color)

            Text(verbatim: transport.label)
                .bitchatFont(size: 12, weight: .medium)
                .foregroundColor(transport.color)
                .lineLimit(1)

            if let trustDetail {
                Text(verbatim: "·")
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary.opacity(0.7))

                if let detailIcon = trustDetail.icon {
                    Image(systemName: detailIcon)
                        .font(.bitchatSystem(size: 10, weight: .medium))
                        .foregroundColor(trustDetail.color)
                }

                Text(verbatim: trustDetail.text)
                    .bitchatFont(size: 12)
                    .foregroundColor(trustDetail.color)
                    .lineLimit(1)
            }
        }
    }

    private func transportPresentation(for peer: MeshPeerRow) -> (icon: String, label: String, color: Color) {
        if peer.isMe {
            return ("antenna.radiowaves.left.and.right", "#mesh", palette.secondary)
        } else if peer.isConnected {
            return ("antenna.radiowaves.left.and.right", Strings.transportBluetooth, palette.accentBlue)
        } else if peer.isReachable {
            return ("point.3.filled.connected.trianglepath.dotted", Strings.transportRelayed, palette.accentBlue)
        } else if peer.isNostrAvailable {
            return ("globe", Strings.transportNostr, .purple)
        } else {
            return ("antenna.radiowaves.left.and.right.slash", Strings.offline, palette.secondary)
        }
    }

    private func trustDetailLabel(for peer: MeshPeerRow, isVerified: Bool) -> (icon: String?, text: String, color: Color)? {
        guard !peer.isMe, !peer.isBlocked else { return nil }
        if isVerified {
            return (nil, Strings.verifiedShort, .green)
        }
        if peer.showsVouchedBadge {
            return (nil, Strings.vouched, palette.accentBlue)
        }
        switch peer.encryptionStatus {
        case .noiseSecured:
            return ("lock.fill", Strings.encryptedShort, palette.secondary)
        case .noiseHandshaking:
            return ("lock.rotation", Strings.securingShort, palette.secondary)
        case .none:
            return ("lock.slash", peer.encryptionStatus.description, palette.alertRed)
        case .noHandshake, .noiseVerified:
            return nil
        }
    }

    /// One spoken sentence per row: name, how they're reachable, and any
    /// state badges — the visual row is icon soup for VoiceOver otherwise.
    private func accessibilityDescription(for peer: MeshPeerRow) -> String {
        var parts: [String] = [peer.displayName]
        if !peer.isMe {
            if peer.isConnected {
                parts.append(Strings.connected)
            } else if peer.isReachable {
                parts.append(Strings.reachable)
            } else if peer.isNostrAvailable {
                parts.append(Strings.nostr)
            } else {
                parts.append(Strings.offline)
            }
        }
        if peer.showsVouchedBadge { parts.append(Strings.vouched) }
        if peer.hasUnread { parts.append(Strings.unread) }
        if peer.isBlocked { parts.append(Strings.blocked) }
        return parts.joined(separator: ", ")
    }
}
