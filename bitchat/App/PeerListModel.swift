import BitFoundation
import Combine
import Observation
import SwiftUI


@Observable
@MainActor
final class PeerListModel {
    private(set) var meshRows: [MeshPeerRow] = []
    private(set) var geohashPeople: [GeohashPersonRow] = []
    private(set) var groupRows: [GroupChatRow] = []
    private(set) var recentChatRows: [RecentChatRow] = []
    private(set) var inboxRows: [InboxChatRow] = []
    private(set) var reachableMeshPeerCount = 0
    private(set) var connectedMeshPeerCount = 0
    private(set) var visibleGeohashPeerCount = 0
    /// Tracked revision read by `groupInviteCandidates(excludingFingerprints:)`
    /// so open group sheets invalidate under `@Observable` whenever mesh peers,
    /// favorites, Nostr routes, or signing-key state change.
    private var groupInviteCandidateRevision: UInt64 = 0
    /// Tracked revision read by `participantCount(for:)` so channel-picker rows
    /// invalidate under `@Observable` whenever geohash participant state updates.
    private var geohashParticipantRevision: UInt64 = 0

    private struct RefreshSections: OptionSet {
        let rawValue: UInt8
        static let mesh = RefreshSections(rawValue: 1 << 0)
        static let geohash = RefreshSections(rawValue: 1 << 1)
        static let groups = RefreshSections(rawValue: 1 << 2)
        static let recent = RefreshSections(rawValue: 1 << 3)
        static let inbox = RefreshSections(rawValue: 1 << 4)
        static let all: RefreshSections = [.mesh, .geohash, .groups, .recent, .inbox]
    }

    private enum InboxStrings {
        static let nearbyBLE = String(localized: "inbox.status.nearby_ble", defaultValue: "Nearby over Bluetooth", comment: "Subtitle for a friend reachable over Bluetooth")
        static let meshRelayed = String(localized: "inbox.status.mesh_relayed", defaultValue: "Reachable on mesh", comment: "Subtitle for a friend reachable via multi-hop mesh")
        static let nostrReady = String(localized: "inbox.status.nostr_ready", defaultValue: "Encrypted over Nostr · tap to chat", comment: "Subtitle for a friend ready over Nostr")
        static let offline = String(localized: "inbox.status.offline", defaultValue: "Offline · messages queue automatically", comment: "Subtitle for an offline friend")
        static let groupMembersFormat = String(localized: "inbox.group.members", defaultValue: "%lld members · hybrid E2E", comment: "Subtitle for a group with no messages yet")
    }

    @ObservationIgnored private let chatViewModel: ChatViewModel
    @ObservationIgnored private let conversations: ConversationStore
    @ObservationIgnored private let locationChannelsModel: LocationChannelsModel
    @ObservationIgnored private let peerIdentityStore: PeerIdentityStore
    @ObservationIgnored private let locationPresenceStore: LocationPresenceStore
    @ObservationIgnored private let favoritesProvider: @MainActor () -> [Data: FavoritesPersistenceService.FavoriteRelationship]
    /// Memoized SHA-256 hex fingerprints for favorite Noise keys so repeated
    /// inbox refreshes don't re-hash the same 32-byte keys.
    @ObservationIgnored private var fingerprintByNoiseKey: [Data: String] = [:]
    /// The mesh roster `refresh()` builds rows from. Not observed: no view
    /// reads it directly.
    @ObservationIgnored private var allPeers: [BitchatPeer] = []
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private var dirtySections: RefreshSections = []
    @ObservationIgnored private var lastVisibleDisplayNameRevision: UInt64 = 0

    init(
        chatViewModel: ChatViewModel,
        conversations: ConversationStore,
        locationChannelsModel: LocationChannelsModel? = nil,
        peerIdentityStore: PeerIdentityStore? = nil,
        locationPresenceStore: LocationPresenceStore? = nil,
        favoritesProvider: @escaping @MainActor () -> [Data: FavoritesPersistenceService.FavoriteRelationship] = {
            FavoritesPersistenceService.shared.favorites
        }
    ) {
        self.chatViewModel = chatViewModel
        self.conversations = conversations
        self.locationChannelsModel = locationChannelsModel ?? LocationChannelsModel()
        self.peerIdentityStore = peerIdentityStore ?? chatViewModel.peerIdentityStore
        self.locationPresenceStore = locationPresenceStore ?? chatViewModel.locationPresenceStore
        self.favoritesProvider = favoritesProvider
        self.allPeers = chatViewModel.allPeers
        self.lastVisibleDisplayNameRevision = chatViewModel.participantTracker.visibleDisplayNameRevision

        bind()
        refresh(sections: .all)
    }

    func colorForMeshPeer(id peerID: PeerID, isDark: Bool) -> Color {
        chatViewModel.colorForMeshPeer(id: peerID, isDark: isDark)
    }

    func colorForPeer(id peerID: PeerID, isDark: Bool) -> Color {
        chatViewModel.colorForPeer(id: peerID, isDark: isDark)
    }

    func colorForGeohashPerson(id: String, isDark: Bool) -> Color {
        chatViewModel.colorForNostrPubkey(id, isDark: isDark)
    }

    func participantCount(for geohash: String) -> Int {
        _ = geohashParticipantRevision
        return chatViewModel.geohashParticipantCount(for: geohash)
    }

    func startConversation(with peerID: PeerID) {
        chatViewModel.startPrivateChat(with: peerID)
    }

    func openGeohashDirectMessage(with pubkeyHex: String) {
        chatViewModel.startGeohashDM(withPubkeyHex: pubkeyHex)
    }

    func blockGeohashUser(pubkeyHexLowercased: String, displayName: String) {
        chatViewModel.blockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName
        )
    }

    func unblockGeohashUser(pubkeyHexLowercased: String, displayName: String) {
        chatViewModel.unblockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName
        )
    }

    /// Contacts that have a cryptographic signing key and are reachable over
    /// BLE mesh or Nostr, excluding any fingerprints already in `excludingFingerprints`.
    func groupInviteCandidates(excludingFingerprints: Set<String> = []) -> [GroupInviteCandidate] {
        _ = groupInviteCandidateRevision
        let myFingerprint = chatViewModel.myNoiseFingerprint()
        var byFingerprint: [String: GroupInviteCandidate] = [:]

        // 1. Live/known mesh peers
        for peer in allPeers where peer.peerID != chatViewModel.meshService.myPeerID {
            guard !chatViewModel.isPeerBlocked(peer.peerID),
                  let identity = chatViewModel.cryptoIdentity(for: peer.peerID),
                  identity.fingerprint != myFingerprint,
                  !excludingFingerprints.contains(identity.fingerprint) else { continue }
            let meshConnected = chatViewModel.isPeerConnected(peer.peerID)
            let nostrReachable = chatViewModel.nostrReachablePeerID(forFingerprint: identity.fingerprint) != nil
            guard meshConnected || nostrReachable else { continue }
            byFingerprint[identity.fingerprint] = GroupInviteCandidate(
                peerID: peer.peerID,
                fingerprint: identity.fingerprint,
                displayName: peer.displayName,
                isMeshConnected: meshConnected,
                isNostrReachable: nostrReachable
            )
        }

        // 2. Contacts with verified Nostr routes (friend invites, legacy favorites,
        // and mutual 1:1 DM exchanges) that have pinned signing keys.
        for (noiseKey, rel) in favoritesProvider() {
            guard rel.isMutual && rel.hasValidNostrPublicKey else { continue }
            let peerID = PeerID(hexData: noiseKey)
            guard !chatViewModel.isPeerBlocked(peerID),
                  let identity = chatViewModel.cryptoIdentity(for: peerID),
                  identity.fingerprint != myFingerprint,
                  !excludingFingerprints.contains(identity.fingerprint) else { continue }
            let meshConnected = chatViewModel.connectedPeerID(forFingerprint: identity.fingerprint) != nil
            if let existing = byFingerprint[identity.fingerprint] {
                byFingerprint[identity.fingerprint] = GroupInviteCandidate(
                    peerID: existing.peerID,
                    fingerprint: identity.fingerprint,
                    displayName: existing.displayName,
                    isMeshConnected: existing.isMeshConnected || meshConnected,
                    isNostrReachable: true
                )
            } else {
                byFingerprint[identity.fingerprint] = GroupInviteCandidate(
                    peerID: peerID,
                    fingerprint: identity.fingerprint,
                    displayName: rel.peerNickname,
                    isMeshConnected: meshConnected,
                    isNostrReachable: true
                )
            }
        }

        for (noiseKey, route) in chatViewModel.nostrPeerRouteStore.routes {
            let peerID = PeerID(hexData: noiseKey)
            guard !chatViewModel.isPeerBlocked(peerID),
                  let identity = chatViewModel.cryptoIdentity(for: peerID),
                  identity.fingerprint != myFingerprint,
                  !excludingFingerprints.contains(identity.fingerprint) else { continue }
            let meshConnected = chatViewModel.connectedPeerID(forFingerprint: identity.fingerprint) != nil
            if let existing = byFingerprint[identity.fingerprint] {
                byFingerprint[identity.fingerprint] = GroupInviteCandidate(
                    peerID: existing.peerID,
                    fingerprint: identity.fingerprint,
                    displayName: existing.displayName,
                    isMeshConnected: existing.isMeshConnected || meshConnected,
                    isNostrReachable: true
                )
            } else {
                byFingerprint[identity.fingerprint] = GroupInviteCandidate(
                    peerID: peerID,
                    fingerprint: identity.fingerprint,
                    displayName: route.peerNickname,
                    isMeshConnected: meshConnected,
                    isNostrReachable: true
                )
            }
        }

        return byFingerprint.values.sorted {
            if $0.isMeshConnected != $1.isMeshConnected { return $0.isMeshConnected }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    func createGroup(named name: String, memberPeerIDs: [PeerID]) -> CommandResult {
        chatViewModel.groupCoordinator.createGroup(named: name, initialMemberPeerIDs: memberPeerIDs)
    }

    func togglePin(for row: InboxChatRow) {
        InboxPinnedChats.toggle(row.pinKey)
        refresh(sections: .inbox)
    }

    func toggleMute(for row: InboxChatRow) {
        let wasMuted = row.isMuted || chatViewModel.isConversationMuted(for: row.peerID)
        if wasMuted {
            InboxMutedChats.unmute(row.pinKey)
            InboxMutedChats.unmute(row.peerID.id)
            InboxMutedChats.unmute(chatViewModel.canonicalMuteKey(for: row.peerID))
        } else {
            // Store only the contact sheet's key: it still holds when a 64-hex
            // chat moves to the short mesh ID, and no raw alias is left behind.
            InboxMutedChats.toggle(chatViewModel.canonicalMuteKey(for: row.peerID))
        }
        refresh(sections: .inbox)
    }

    func toggleUnread(for row: InboxChatRow) {
        chatViewModel.setInboxConversationUnread(!row.hasUnread, for: row.peerID, pinKey: row.pinKey)
        refresh(sections: [.mesh, .groups, .recent, .inbox])
    }

    func deleteInboxChat(_ row: InboxChatRow) {
        chatViewModel.deleteInboxConversation(
            peerID: row.peerID,
            pinKey: row.pinKey,
            isGroup: row.isGroup
        )
        refresh(sections: [.mesh, .groups, .recent, .inbox])
    }

    /// Filters `inboxRows` by contact/group name, preview text, or the
    /// formatted text or received file name of a message in that conversation.
    func filteredInboxRows(matching query: String) -> [InboxChatRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return inboxRows }

        var directByPeerID: [PeerID: [Conversation]]?
        var directByFingerprint: [String: [Conversation]]?

        func ensureDirectIndexes() {
            guard directByPeerID == nil else { return }
            var byPeer: [PeerID: [Conversation]] = [:]
            var byFP: [String: [Conversation]] = [:]
            for (id, conversation) in conversations.conversationsByID {
                guard case .direct(let handle) = id, !conversation.messages.isEmpty else { continue }
                let peerID = handle.routingPeerID
                byPeer[peerID, default: []].append(conversation)
                if !peerID.isGroup, let fp = chatViewModel.getFingerprint(for: peerID) {
                    byFP[fp, default: []].append(conversation)
                }
            }
            directByPeerID = byPeer
            directByFingerprint = byFP
        }

        var results: [InboxChatRow] = []
        results.reserveCapacity(inboxRows.count)
        for row in inboxRows {
            if row.displayName.localizedCaseInsensitiveContains(trimmed)
                || row.subtitle.localizedCaseInsensitiveContains(trimmed) {
                results.append(row)
                continue
            }
            // Never surface per-chat RAM-only (`.ephemeral`) message text (or
            // unverified previews while durable timers are still loading) in
            // inbox search snippets.
            guard row.disappearingTimer != .ephemeral,
                  !chatViewModel.encryptedHistoryStore.hasPendingTimerLoad else { continue }
            ensureDirectIndexes()
            if let snippet = latestMatchingMessageSnippet(
                for: row,
                query: trimmed,
                directByPeerID: directByPeerID ?? [:],
                directByFingerprint: directByFingerprint ?? [:]
            ) {
                results.append(
                    InboxChatRow(
                        peerID: row.peerID,
                        pinKey: row.pinKey,
                        displayName: row.displayName,
                        subtitle: snippet,
                        lastActivity: row.lastActivity,
                        hasUnread: row.hasUnread,
                        isPinned: row.isPinned,
                        isMuted: row.isMuted,
                        isGroup: row.isGroup,
                        memberCount: row.memberCount,
                        isFavorite: row.isFavorite,
                        reachability: row.reachability,
                        disappearingTimer: row.disappearingTimer
                    )
                )
            }
        }
        return results
    }

    private func latestMatchingMessageSnippet(
        for row: InboxChatRow,
        query: String,
        directByPeerID: [PeerID: [Conversation]],
        directByFingerprint: [String: [Conversation]]
    ) -> String? {
        var candidates: [Conversation] = []
        if row.isGroup {
            candidates = directByPeerID[row.peerID] ?? []
        } else {
            if let direct = directByPeerID[row.peerID] {
                candidates.append(contentsOf: direct)
            }
            let targetFingerprint = chatViewModel.getFingerprint(for: row.peerID)
                ?? (row.pinKey != row.peerID.id ? row.pinKey : nil)
            if let targetFingerprint, let byFP = directByFingerprint[targetFingerprint] {
                for conversation in byFP where !candidates.contains(where: { $0 === conversation }) {
                    candidates.append(conversation)
                }
            }
        }
        guard !candidates.isEmpty else { return nil }

        var bestMessage: BitchatMessage?
        for conversation in candidates {
            if let hit = conversation.messages.last(where: { message in
                guard message.sender != "system",
                      MessageInteractionCodec.parseReaction(from: message.content) == nil else {
                    return false
                }
                return MessageInteractionCodec.matchesFormattedPreview(
                    content: message.content,
                    sender: row.isGroup ? message.sender : nil,
                    trimmedQuery: query
                )
            }) {
                if bestMessage == nil || hit.timestamp > bestMessage!.timestamp {
                    bestMessage = hit
                }
            }
        }
        return bestMessage.map {
            MessageInteractionCodec.formattedPreview(
                for: $0.content,
                sender: row.isGroup ? $0.sender : nil
            )
        }
    }

    private func bind() {
        // No equality guard: `BitchatPeer.==` compares only peer IDs, so a
        // rename or a connection, favorite or petname change looks unchanged,
        // and blocking someone republishes identical peers. The refresh is
        // coalesced with per-section dirty flags, and rows are compared in
        // full before they're written.
        chatViewModel.$allPeers
            .receive(on: DispatchQueue.main)
            .sink { [weak self] peers in
                guard let self else { return }
                self.allPeers = peers
                self.setNeedsRefresh([.mesh, .recent, .inbox])
            }
            .store(in: &cancellables)

        chatViewModel.$nickname
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.mesh)
            }
            .store(in: &cancellables)

        locationPresenceStore.$teleportedGeo
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.geohash)
            }
            .store(in: &cancellables)

        locationPresenceStore.$geoNicknames
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh([.geohash, .recent, .inbox])
            }
            .store(in: &cancellables)

        conversations.$unreadConversations
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh([.mesh, .groups, .recent, .inbox])
            }
            .store(in: &cancellables)

        // Direct-conversation changes reorder or create recent-chat and inbox
        // rows. Filtered to `.direct` so public-timeline traffic never
        // triggers a rebuild, `.statusChanged` is ignored (delivery ticks don't
        // affect inbox/recent rows), and scoped to `.recent`/`.inbox` so mesh
        // and geohash rosters aren't rebuilt on every DM.
        conversations.changes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                if case .statusChanged = change { return }
                guard case .direct = Self.changedConversationID(change) else { return }
                self?.setNeedsRefresh([.recent, .inbox])
            }
            .store(in: &cancellables)

        // Mesh rows too: verified group bindings give a peer a Nostr route.
        chatViewModel.groupStore.$groups
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh([.mesh, .groups, .inbox])
            }
            .store(in: &cancellables)

        chatViewModel.encryptedHistoryStore.$timers
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.inbox)
            }
            .store(in: &cancellables)

        chatViewModel.encryptedHistoryStore.$hasPendingTimerLoad
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.inbox)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .favoriteStatusChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupInviteCandidateRevision &+= 1
                self?.setNeedsRefresh([.mesh, .inbox])
            }
            .store(in: &cancellables)

        peerIdentityStore.$encryptionStatuses
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.mesh)
            }
            .store(in: &cancellables)

        peerIdentityStore.$verifiedFingerprints
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.mesh)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: Notification.Name("peerStatusUpdated"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh([.mesh, .recent, .inbox])
            }
            .store(in: &cancellables)

        chatViewModel.nostrPeerRouteStore.$routes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupInviteCandidateRevision &+= 1
                self?.setNeedsRefresh([.mesh, .inbox])
            }
            .store(in: &cancellables)

        chatViewModel.participantTracker.$visiblePeople
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.geohashParticipantRevision &+= 1
                var sections: RefreshSections = [.geohash, .recent]
                let displayNameRev = self.chatViewModel.participantTracker.visibleDisplayNameRevision
                if displayNameRev != self.lastVisibleDisplayNameRevision {
                    self.lastVisibleDisplayNameRevision = displayNameRev
                    sections.insert(.inbox)
                }
                self.setNeedsRefresh(sections)
            }
            .store(in: &cancellables)

        // Counts of sampled geohashes (Places rows) change with no roster
        // publish; the tracker signals them only with `objectWillChange`.
        chatViewModel.participantTracker.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.geohashParticipantRevision &+= 1
            }
            .store(in: &cancellables)

        locationChannelsModel.selectedChannelPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh([.geohash, .recent])
            }
            .store(in: &cancellables)

        locationChannelsModel.teleportedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.geohash)
            }
            .store(in: &cancellables)

        locationChannelsModel.availableChannelsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.geohash)
            }
            .store(in: &cancellables)

        // The contact sheet mutes through ChatViewModel, not through this model.
        NotificationCenter.default.publisher(for: InboxMutedChats.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.inbox)
            }
            .store(in: &cancellables)
    }

    /// Rebuilds the rows now. The geohash roster republishes only when
    /// membership or names change, so its recency order goes stale while the
    /// same people stay active; the people sheet calls this as it opens.
    func refreshNow() {
        dirtySections = []
        refresh(sections: .all)
    }

    /// Scoped refresh for the geohash people drawer without rebuilding mesh,
    /// groups, recent chats, or inbox rows.
    func refreshGeohashNow() {
        dirtySections.remove(.geohash)
        refresh(sections: .geohash)
    }

    /// Coalesces bursts of triggers into one rebuild per main-queue turn: a
    /// participant event republishes the roster and the teleport set, and a
    /// mesh snapshot touches peers, unread and encryption state at once.
    private func setNeedsRefresh(_ sections: RefreshSections) {
        dirtySections.formUnion(sections)
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshScheduled = false
                let sectionsToRefresh = self.dirtySections
                self.dirtySections = []
                guard !sectionsToRefresh.isEmpty else { return }
                self.refresh(sections: sectionsToRefresh)
            }
        }
    }

    private func refresh(sections: RefreshSections) {
        let unreadPeerIDs = conversations.unreadDirectRoutingPeerIDs()
        let groupNostrShortIDs: Set<String> = (sections.contains(.mesh) || sections.contains(.inbox))
            ? chatViewModel.groupNostrShortPeerIDs()
            : []

        let nextMeshRows: [MeshPeerRow]
        if sections.contains(.mesh) {
            let myPeerID = chatViewModel.meshService.myPeerID
            let built = allPeers.map { peer in
                let isMe = peer.peerID == myPeerID
                let fingerprint = isMe ? nil : chatViewModel.getFingerprint(for: peer.peerID)
                let isVerifiedFingerprint = fingerprint.map { peerIdentityStore.isVerified($0) } ?? false
                let verifiedBadge = !peer.isConnected && isVerifiedFingerprint
                // Vouched is subordinate to verified: never show both seals.
                let vouchedBadge = !isVerifiedFingerprint
                    && (fingerprint.map { chatViewModel.isVouchedFingerprint($0) } ?? false)

                return MeshPeerRow(
                    peerID: peer.peerID,
                    displayName: isMe ? chatViewModel.nickname : peer.displayName,
                    isMe: isMe,
                    hasUnread: chatViewModel.hasUnreadMessages(for: peer.peerID, unreadPeerIDs: unreadPeerIDs),
                    isBlocked: !isMe && chatViewModel.isPeerBlocked(peer.peerID),
                    isFavorite: peer.favoriteStatus?.isFavorite ?? false,
                    isConnected: peer.isConnected,
                    isReachable: peer.isReachable,
                    isNostrAvailable: peer.connectionState == .nostrAvailable
                        || (!isMe && chatViewModel.hasDirectNostrRoute(for: peer.peerID, precomputedGroupShortIDs: groupNostrShortIDs)),
                    encryptionStatus: chatViewModel.getEncryptionStatus(for: peer.peerID),
                    showsVerifiedBadgeWhenOffline: verifiedBadge,
                    showsVouchedBadge: vouchedBadge
                )
            }

            let meshCounts = built.reduce(into: (reachable: 0, connected: 0)) { counts, row in
                guard !row.isMe else { return }
                if row.isConnected {
                    counts.connected += 1
                    counts.reachable += 1
                } else if row.isReachable {
                    counts.reachable += 1
                }
            }

            let meshChanged = self.meshRows != built
            if meshChanged {
                self.meshRows = built
                groupInviteCandidateRevision &+= 1
            }
            if reachableMeshPeerCount != meshCounts.reachable { reachableMeshPeerCount = meshCounts.reachable }
            if connectedMeshPeerCount != meshCounts.connected { connectedMeshPeerCount = meshCounts.connected }
            nextMeshRows = built
        } else {
            nextMeshRows = self.meshRows
        }

        let nextGeohashPeople: [GeohashPersonRow]
        if sections.contains(.geohash) {
            let built = buildGeohashPeople()
            if self.geohashPeople != built {
                self.geohashPeople = built
                geohashParticipantRevision &+= 1
            }
            if visibleGeohashPeerCount != built.count { visibleGeohashPeerCount = built.count }
            nextGeohashPeople = built
        } else {
            nextGeohashPeople = self.geohashPeople
        }

        let nextGroupRows: [GroupChatRow]
        if sections.contains(.groups) {
            let built = buildGroupRows(unreadPeerIDs: unreadPeerIDs)
            if self.groupRows != built { self.groupRows = built }
            nextGroupRows = built
        } else {
            nextGroupRows = self.groupRows
        }

        if sections.contains(.recent) {
            let built = buildRecentChatRows(
                meshRows: nextMeshRows,
                geohashPeople: nextGeohashPeople,
                unreadPeerIDs: unreadPeerIDs
            )
            if self.recentChatRows != built { self.recentChatRows = built }
        }

        if sections.contains(.inbox) {
            let built = buildInboxRows(
                meshRows: nextMeshRows,
                groupRows: nextGroupRows,
                unreadPeerIDs: unreadPeerIDs,
                groupNostrShortIDs: groupNostrShortIDs
            )
            if self.inboxRows != built { self.inboxRows = built }
        }
    }

    private func cachedFingerprint(forNoiseKey noiseKey: Data) -> String {
        if let cached = fingerprintByNoiseKey[noiseKey] {
            return cached
        }
        let fingerprint = noiseKey.sha256Fingerprint()
        if fingerprintByNoiseKey.count >= 512 {
            fingerprintByNoiseKey.removeAll(keepingCapacity: true)
        }
        fingerprintByNoiseKey[noiseKey] = fingerprint
        return fingerprint
    }

    private static func fallbackSubtitle(for reachability: InboxChatRow.Reachability) -> String {
        switch reachability {
        case .meshConnected: return InboxStrings.nearbyBLE
        case .meshReachable: return InboxStrings.meshRelayed
        case .nostr: return InboxStrings.nostrReady
        case .offline, .group: return InboxStrings.offline
        }
    }

    private static func inboxPreview(
        for message: BitchatMessage?,
        sender: String? = nil,
        timer: DisappearingTimer,
        timersPendingLoad: Bool,
        fallback: String
    ) -> String {
        guard let message else { return fallback }
        if timer == .ephemeral {
            return DisappearingTimer.ephemeral.shortLabel
        }
        if timersPendingLoad {
            return fallback
        }
        return MessageInteractionCodec.formattedPreview(for: message.content, sender: sender)
    }

    private func buildInboxRows(
        meshRows: [MeshPeerRow],
        groupRows: [GroupChatRow],
        unreadPeerIDs: Set<PeerID>,
        groupNostrShortIDs: Set<String>
    ) -> [InboxChatRow] {
        var rowsByKey: [String: InboxChatRow] = [:]
        let pinnedKeys = InboxPinnedChats.pinnedKeys()
        let mutedKeys = InboxMutedChats.mutedKeys()

        let myPeerID = chatViewModel.meshService.myPeerID
        let isCurrentUser: (BitchatMessage) -> Bool = { message in
            message.isOwn(myPeerID: myPeerID, myGeoChatPeerID: nil)
        }

        let timersPendingLoad = chatViewModel.encryptedHistoryStore.hasPendingTimerLoad
        let timerLookup = chatViewModel.makeDisappearingTimerLookup { [self] noiseKey in
            cachedFingerprint(forNoiseKey: noiseKey)
        }

        // 1. Groups
        for group in groupRows {
            let chatTimer = timerLookup.timer(for: group.peerID)
            let lastMsg = conversations.conversationsByID[.directPeer(group.peerID)].flatMap {
                MessageInteractionCodec.latestPreviewMessage(in: $0.messages, isCurrentUser: isCurrentUser)
            }
            let fallback = String(
                format: InboxStrings.groupMembersFormat,
                locale: .current,
                group.memberCount
            )
            let preview = Self.inboxPreview(
                for: lastMsg,
                sender: lastMsg?.sender,
                timer: chatTimer,
                timersPendingLoad: timersPendingLoad,
                fallback: fallback
            )
            let key = group.peerID.id
            rowsByKey[key] = InboxChatRow(
                peerID: group.peerID,
                pinKey: key,
                displayName: group.name,
                subtitle: preview,
                lastActivity: lastMsg?.timestamp,
                hasUnread: group.hasUnread,
                isPinned: pinnedKeys.contains(key),
                isMuted: mutedKeys.contains(key),
                isGroup: true,
                memberCount: group.memberCount,
                isFavorite: false,
                reachability: .group,
                disappearingTimer: chatTimer
            )
        }

        // Index mesh rows by fingerprint & peerID for status lookup.
        var meshByFingerprint: [String: MeshPeerRow] = [:]
        meshByFingerprint.reserveCapacity(meshRows.count)
        var meshByPeerID: [PeerID: MeshPeerRow] = [:]
        meshByPeerID.reserveCapacity(meshRows.count)
        for row in meshRows where !row.isMe {
            meshByPeerID[row.peerID] = row
            if let fp = chatViewModel.getFingerprint(for: row.peerID) {
                meshByFingerprint[fp] = row
            }
        }

        // Single O(C) pass over direct (non-group) conversations to index the
        // latest preview message by peerID and fingerprint, turning the
        // favorites + other-DM loops below from O(F * C) into O(F + C).
        struct DirectSummary {
            let peerID: PeerID
            let fingerprint: String?
            let lastMessage: BitchatMessage
        }
        var directSummaries: [DirectSummary] = []
        var latestByPeerID: [PeerID: BitchatMessage] = [:]
        var latestByFingerprint: [String: BitchatMessage] = [:]

        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            guard !peerID.isGroup,
                  let lastMsg = MessageInteractionCodec.latestPreviewMessage(
                      in: conversation.messages,
                      isCurrentUser: isCurrentUser
                  ) else { continue }

            let fingerprint = chatViewModel.getFingerprint(for: peerID)
            directSummaries.append(DirectSummary(peerID: peerID, fingerprint: fingerprint, lastMessage: lastMsg))

            if let existing = latestByPeerID[peerID] {
                if lastMsg.timestamp > existing.timestamp {
                    latestByPeerID[peerID] = lastMsg
                }
            } else {
                latestByPeerID[peerID] = lastMsg
            }

            if let fingerprint {
                if let existing = latestByFingerprint[fingerprint] {
                    if lastMsg.timestamp > existing.timestamp {
                        latestByFingerprint[fingerprint] = lastMsg
                    }
                } else {
                    latestByFingerprint[fingerprint] = lastMsg
                }
            }
        }

        // Shared builder for contacts from favorites and mutual-DM Nostr routes.
        func makeContactInboxRow(
            noiseKey: Data,
            fingerprint: String,
            fallbackNickname: String,
            fallbackDate: Date,
            isFavorite: Bool,
            nostrAvailable: Bool
        ) -> (targetPeerID: PeerID, row: InboxChatRow) {
            let peerID = PeerID(hexData: noiseKey)
            let meshRow = meshByFingerprint[fingerprint]
            let targetPeerID = meshRow?.peerID ?? peerID

            let directMsg = latestByPeerID[targetPeerID]
            let fpMsg = latestByFingerprint[fingerprint]
            let lastMsg: BitchatMessage?
            switch (directMsg, fpMsg) {
            case let (a?, b?): lastMsg = a.timestamp >= b.timestamp ? a : b
            case let (a?, nil): lastMsg = a
            case let (nil, b?): lastMsg = b
            case (nil, nil): lastMsg = nil
            }

            let reachability: InboxChatRow.Reachability
            if meshRow?.isConnected == true {
                reachability = .meshConnected
            } else if meshRow?.isReachable == true {
                reachability = .meshReachable
            } else if nostrAvailable {
                reachability = .nostr
            } else {
                reachability = .offline
            }

            let fallbackSubtitle = Self.fallbackSubtitle(for: reachability)

            let chatTimer = timerLookup.timer(
                for: targetPeerID,
                alternatePeerID: peerID,
                fingerprint: fingerprint
            )
            let subtitle = Self.inboxPreview(
                for: lastMsg,
                timer: chatTimer,
                timersPendingLoad: timersPendingLoad,
                fallback: fallbackSubtitle
            )

            let row = InboxChatRow(
                peerID: targetPeerID,
                pinKey: fingerprint,
                displayName: meshRow?.displayName ?? fallbackNickname,
                subtitle: subtitle,
                lastActivity: lastMsg?.timestamp ?? fallbackDate,
                hasUnread: chatViewModel.hasUnreadMessages(for: targetPeerID, unreadPeerIDs: unreadPeerIDs),
                isPinned: pinnedKeys.contains(fingerprint),
                isMuted: mutedKeys.contains(fingerprint),
                isGroup: false,
                memberCount: 0,
                isFavorite: isFavorite,
                reachability: reachability,
                disappearingTimer: chatTimer
            )
            return (targetPeerID, row)
        }

        // 2. Mutual favorites / invited friends (always shown in Inbox even before first message)
        var favoriteFingerprintByPeerID: [PeerID: String] = [:]
        for (noiseKey, rel) in favoritesProvider() where rel.isFavorite {
            let peerID = PeerID(hexData: noiseKey)
            guard !chatViewModel.isPeerBlocked(peerID) else { continue }
            let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
            favoriteFingerprintByPeerID[peerID] = fingerprint
            let (targetPeerID, row) = makeContactInboxRow(
                noiseKey: noiseKey,
                fingerprint: fingerprint,
                fallbackNickname: rel.peerNickname,
                fallbackDate: rel.lastUpdated,
                isFavorite: true,
                nostrAvailable: rel.isMutual && rel.hasValidNostrPublicKey
            )
            favoriteFingerprintByPeerID[targetPeerID] = fingerprint
            rowsByKey[fingerprint] = row
        }

        // 2b. Contacts learned from mutual 1:1 DM Nostr route exchanges
        for (noiseKey, route) in chatViewModel.nostrPeerRouteStore.routes {
            let peerID = PeerID(hexData: noiseKey)
            guard !chatViewModel.isPeerBlocked(peerID) else { continue }
            let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
            favoriteFingerprintByPeerID[peerID] = fingerprint
            if rowsByKey[fingerprint] != nil { continue }
            let (targetPeerID, row) = makeContactInboxRow(
                noiseKey: noiseKey,
                fingerprint: fingerprint,
                fallbackNickname: route.peerNickname,
                fallbackDate: route.updatedAt,
                isFavorite: false,
                nostrAvailable: true
            )
            favoriteFingerprintByPeerID[targetPeerID] = fingerprint
            rowsByKey[fingerprint] = row
        }

        // 3. Any other direct conversations that have messages (e.g. mesh passerby or GeoDM)
        for summary in directSummaries {
            let peerID = summary.peerID
            let lastMsg = summary.lastMessage
            guard !chatViewModel.isPeerBlocked(peerID) else { continue }
            let fingerprint = summary.fingerprint ?? favoriteFingerprintByPeerID[peerID]
            let key = fingerprint ?? peerID.id
            if let existing = rowsByKey[key] {
                if let existingDate = existing.lastActivity, existingDate >= lastMsg.timestamp {
                    continue
                }
            }
            let meshRow = meshByPeerID[peerID] ?? fingerprint.flatMap { meshByFingerprint[$0] }
            let reachability: InboxChatRow.Reachability = {
                if meshRow?.isConnected == true { return .meshConnected }
                if meshRow?.isReachable == true { return .meshReachable }
                if peerID.isGeoDM || chatViewModel.hasDirectNostrRoute(for: peerID, precomputedGroupShortIDs: groupNostrShortIDs) { return .nostr }
                return .offline
            }()
            let chatTimer = timerLookup.timer(
                for: peerID,
                alternatePeerID: meshRow?.peerID,
                fingerprint: fingerprint
            )
            let subtitle = Self.inboxPreview(
                for: lastMsg,
                timer: chatTimer,
                timersPendingLoad: timersPendingLoad,
                fallback: Self.fallbackSubtitle(for: reachability)
            )
            rowsByKey[key] = InboxChatRow(
                peerID: meshRow?.peerID ?? peerID,
                pinKey: key,
                displayName: meshRow?.displayName ?? displayName(for: peerID),
                subtitle: subtitle,
                lastActivity: lastMsg.timestamp,
                hasUnread: chatViewModel.hasUnreadMessages(for: peerID, unreadPeerIDs: unreadPeerIDs),
                isPinned: pinnedKeys.contains(key),
                // The contact sheet stores the SHA-256 key for a 64-hex chat.
                isMuted: mutedKeys.contains(key) || chatViewModel.isConversationMuted(for: peerID),
                isGroup: false,
                memberCount: 0,
                isFavorite: meshRow?.isFavorite ?? false,
                reachability: reachability,
                disappearingTimer: chatTimer
            )
        }

        return rowsByKey.values.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.hasUnread != rhs.hasUnread { return lhs.hasUnread }
            let lDate = lhs.lastActivity ?? .distantPast
            let rDate = rhs.lastActivity ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Direct conversations with people absent from the rosters above:
    /// the offline passerby DM, the geoDM from a channel since left. Rows
    /// kept under both an ephemeral and a stable peer ID collapse to
    /// one row per identity (newest activity wins), matching how the
    /// private-chat coordinators consolidate on open.
    private func buildRecentChatRows(
        meshRows: [MeshPeerRow],
        geohashPeople: [GeohashPersonRow],
        unreadPeerIDs: Set<PeerID>
    ) -> [RecentChatRow] {
        // A conversation can be keyed by the stable Noise peer ID while the
        // roster lists the ephemeral one — compare fingerprints too.
        var visibleIdentities = Set<String>()
        for row in meshRows {
            visibleIdentities.insert(row.peerID.id)
            if let fingerprint = chatViewModel.getFingerprint(for: row.peerID) {
                visibleIdentities.insert(fingerprint)
            }
        }
        // Someone visible in the geohash section must not also get a chat
        // row: their GeoDM conversation is keyed by the nostr_ form of the
        // same pubkey the roster lists.
        for person in geohashPeople {
            visibleIdentities.insert(PeerID(nostr_: person.id).id)
        }

        struct Candidate {
            let peerID: PeerID
            let lastActivity: Date
        }
        var bestByIdentity: [String: Candidate] = [:]

        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            // Groups have their own section; blocked people get no row.
            guard !peerID.isGroup else { continue }
            guard let lastMessage = conversation.messages.last else { continue }
            guard !chatViewModel.isPeerBlocked(peerID) else { continue }

            let fingerprint = chatViewModel.getFingerprint(for: peerID)
            if visibleIdentities.contains(peerID.id) { continue }
            if let fingerprint, visibleIdentities.contains(fingerprint) { continue }

            let identityKey = fingerprint ?? peerID.id
            if let existing = bestByIdentity[identityKey],
               existing.lastActivity >= lastMessage.timestamp {
                continue
            }
            bestByIdentity[identityKey] = Candidate(peerID: peerID, lastActivity: lastMessage.timestamp)
        }

        return bestByIdentity.values
            .sorted { $0.lastActivity > $1.lastActivity }
            .map { candidate in
                RecentChatRow(
                    peerID: candidate.peerID,
                    displayName: displayName(for: candidate.peerID),
                    hasUnread: chatViewModel.hasUnreadMessages(for: candidate.peerID, unreadPeerIDs: unreadPeerIDs),
                    lastActivity: candidate.lastActivity
                )
            }
    }

    /// GeoDM conversations resolve through the Nostr mapping —
    /// `resolveNickname` only consults mesh identity sources and would
    /// render a `nostr_…` key as an opaque `anonnost` fallback.
    private func displayName(for peerID: PeerID) -> String {
        if peerID.isGeoDM {
            return chatViewModel.geohashDisplayName(for: peerID)
        }
        return chatViewModel.resolveNickname(for: peerID)
    }

    private static func changedConversationID(_ change: ConversationChange) -> ConversationID {
        switch change {
        case .appended(let id, _),
             .updated(let id, _),
             .statusChanged(let id, _, _),
             .messageRemoved(let id, _),
             .cleared(let id),
             .removed(let id),
             .unreadChanged(let id, _):
            return id
        case .migrated(_, let to):
            return to
        }
    }

    private func buildGroupRows(unreadPeerIDs: Set<PeerID>) -> [GroupChatRow] {
        let myFingerprint = chatViewModel.meshService.noiseIdentityFingerprint()
        return chatViewModel.groupStore.groups.map { group in
            GroupChatRow(
                peerID: group.peerID,
                name: group.name,
                memberCount: group.members.count,
                isCreator: group.creatorFingerprint == myFingerprint,
                hasUnread: chatViewModel.hasUnreadMessages(for: group.peerID, unreadPeerIDs: unreadPeerIDs)
            )
        }
    }

    private func buildGeohashPeople() -> [GeohashPersonRow] {
        let myHex = currentGeohashIdentityHex()
        let teleportedSet: Set<String> = locationPresenceStore.teleportedGeo.isEmpty
            ? []
            : Set(locationPresenceStore.teleportedGeo.map { $0.lowercased() })

        return chatViewModel.visibleGeohashPeople().map { person in
            let isMe = person.id == myHex
            let isTeleported = (!teleportedSet.isEmpty && teleportedSet.contains(person.id.lowercased()))
                || (isMe && locationChannelsModel.teleported)
            return GeohashPersonRow(
                id: person.id,
                displayName: person.displayName,
                isMe: isMe,
                isTeleported: isTeleported,
                isBlocked: !isMe && chatViewModel.isGeohashUserBlocked(pubkeyHexLowercased: person.id)
            )
        }
    }

    private func currentGeohashIdentityHex() -> String? {
        guard case .location(let channel) = locationChannelsModel.selectedChannel,
              let identity = chatViewModel.geohashIdentity(for: channel.geohash) else {
            return nil
        }

        return identity.publicKeyHex.lowercased()
    }
}
