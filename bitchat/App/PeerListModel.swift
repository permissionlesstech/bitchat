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
    @ObservationIgnored private var lastObservedTeleportedGeoRevision: UInt64 = 0
    @ObservationIgnored private var lastObservedGeoNicknamesRevision: UInt64 = 0
    @ObservationIgnored private var cachedGroupInviteCandidates: (revision: UInt64, candidates: [GroupInviteCandidate])?
    @ObservationIgnored private var inboxSearchCacheVersion: UInt64 = 0
    @ObservationIgnored private var cachedInboxSearch: (version: UInt64, query: String, rows: [InboxChatRow])?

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
        self.lastObservedTeleportedGeoRevision = self.locationPresenceStore.teleportedGeoRevision
        self.lastObservedGeoNicknamesRevision = self.locationPresenceStore.geoNicknamesRevision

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
    /// BLE mesh or Nostr, excluding any fingerprints already in `excludingFingerprints`
    /// and any mesh- or Nostr-blocked contacts.
    func groupInviteCandidates(excludingFingerprints: Set<String> = []) -> [GroupInviteCandidate] {
        let rev = groupInviteCandidateRevision
        let allCandidates: [GroupInviteCandidate]
        if let cached = cachedGroupInviteCandidates, cached.revision == rev {
            allCandidates = cached.candidates
        } else {
            let built = buildAllGroupInviteCandidates()
            cachedGroupInviteCandidates = (rev, built)
            allCandidates = built
        }
        guard !excludingFingerprints.isEmpty else { return allCandidates }
        return allCandidates.filter { !excludingFingerprints.contains($0.fingerprint) }
    }

    private func buildAllGroupInviteCandidates() -> [GroupInviteCandidate] {
        let myFingerprint = chatViewModel.myNoiseFingerprint()
        let favorites = favoritesProvider()
        let blockLookup = ContactBlockLookup(
            chatViewModel: chatViewModel,
            favorites: favorites,
            fingerprintForNoiseKey: cachedFingerprint(forNoiseKey:)
        )
        var byFingerprint: [String: GroupInviteCandidate] = [:]

        func mergeNostrCandidate(noiseKey: Data, displayName: String, rawPubkey: String?) {
            guard !blockLookup.isNostrPubkeyBlocked(rawPubkey) else { return }
            let peerID = PeerID(hexData: noiseKey)
            let validNoiseKey = noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                ? noiseKey
                : nil
            let precomputedFingerprint = validNoiseKey.map { cachedFingerprint(forNoiseKey: $0) }
            guard !blockLookup.isBlocked(peerID: peerID, noiseKey: validNoiseKey, fingerprint: precomputedFingerprint),
                  let identity = chatViewModel.cryptoIdentity(for: peerID),
                  identity.fingerprint != myFingerprint,
                  !blockLookup.isBlocked(peerID: peerID, noiseKey: validNoiseKey, fingerprint: identity.fingerprint) else {
                return
            }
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
                    displayName: displayName,
                    isMeshConnected: meshConnected,
                    isNostrReachable: true
                )
            }
        }

        // 1. Live/known mesh peers
        for peer in allPeers where peer.peerID != chatViewModel.meshService.myPeerID {
            let validNoiseKey = peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                ? peer.noisePublicKey
                : nil
            guard let identity = chatViewModel.cryptoIdentity(for: peer.peerID),
                  identity.fingerprint != myFingerprint,
                  !blockLookup.isBlocked(
                      peerID: peer.peerID,
                      noiseKey: validNoiseKey,
                      fingerprint: identity.fingerprint,
                      peer: peer
                  ) else { continue }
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
        for (noiseKey, rel) in favorites {
            guard rel.isMutual && rel.hasValidNostrPublicKey else { continue }
            mergeNostrCandidate(
                noiseKey: noiseKey,
                displayName: rel.peerNickname,
                rawPubkey: rel.peerNostrPublicKey
            )
        }

        for (noiseKey, route) in blockLookup.routes {
            mergeNostrCandidate(
                noiseKey: noiseKey,
                displayName: route.peerNickname,
                rawPubkey: route.nostrPubkeyHex
            )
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
        cachedGroupInviteCandidates = nil
        groupInviteCandidateRevision &+= 1
        inboxSearchCacheVersion &+= 1
        refresh(sections: [.mesh, .groups, .recent, .inbox])
    }

    /// Filters `inboxRows` by contact/group name, preview text, or the
    /// formatted text or received file name of a message in that conversation.
    func filteredInboxRows(matching query: String) -> [InboxChatRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return inboxRows }
        if let cached = cachedInboxSearch,
           cached.version == inboxSearchCacheVersion,
           cached.query == trimmed {
            return cached.rows
        }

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
        cachedInboxSearch = (inboxSearchCacheVersion, trimmed, results)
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

        chatViewModel.nicknamePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsRefresh(.mesh)
            }
            .store(in: &cancellables)

        observeLocationPresenceStore()

        // Direct-conversation changes reorder or create recent-chat and inbox
        // rows; unread/removal/migration changes also update unread badges on
        // mesh and group rows. Filtered to `.direct` so public-timeline traffic
        // never triggers a rebuild, `.statusChanged` is ignored (delivery ticks
        // don't affect inbox/recent rows), and regular message events stay
        // scoped to `.recent`/`.inbox` so mesh/geohash rosters aren't rebuilt.
        conversations.changes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                if case .statusChanged = change { return }
                guard case .direct = Self.changedConversationID(change) else { return }
                self?.inboxSearchCacheVersion &+= 1
                switch change {
                case .unreadChanged, .removed, .migrated:
                    self?.setNeedsRefresh([.mesh, .groups, .recent, .inbox])
                default:
                    self?.setNeedsRefresh([.recent, .inbox])
                }
            }
            .store(in: &cancellables)

        // Mesh rows too: verified group bindings give a peer a Nostr route.
        chatViewModel.groupStore.$groups
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupInviteCandidateRevision &+= 1
                self?.setNeedsRefresh([.mesh, .groups, .recent, .inbox])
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
                self?.setNeedsRefresh([.mesh, .recent, .inbox])
            }
            .store(in: &cancellables)

        observePeerIdentityStore()

        NotificationCenter.default.publisher(for: Notification.Name("peerStatusUpdated"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cachedGroupInviteCandidates = nil
                self?.groupInviteCandidateRevision &+= 1
                self?.setNeedsRefresh([.mesh, .recent, .inbox])
            }
            .store(in: &cancellables)

        chatViewModel.nostrPeerRouteStore.$routes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupInviteCandidateRevision &+= 1
                self?.setNeedsRefresh([.mesh, .recent, .inbox])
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

        NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.groupInviteCandidateRevision &+= 1
                self?.setNeedsRefresh([.mesh, .recent, .inbox])
            }
            .store(in: &cancellables)
    }

    private func observeLocationPresenceStore() {
        withObservationTracking {
            _ = locationPresenceStore.teleportedGeoRevision
            _ = locationPresenceStore.geoNicknamesRevision
        } onChange: { [weak self] in
            guard self != nil else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.handleLocationPresenceChange()
                }
            }
        }
    }

    private func handleLocationPresenceChange() {
        let teleportedRevision = locationPresenceStore.teleportedGeoRevision
        let nicknamesRevision = locationPresenceStore.geoNicknamesRevision
        var sections: RefreshSections = []
        if teleportedRevision != lastObservedTeleportedGeoRevision {
            lastObservedTeleportedGeoRevision = teleportedRevision
            sections.insert(.geohash)
        }
        if nicknamesRevision != lastObservedGeoNicknamesRevision {
            lastObservedGeoNicknamesRevision = nicknamesRevision
            sections.formUnion([.geohash, .recent, .inbox])
        }
        observeLocationPresenceStore()
        if !sections.isEmpty {
            setNeedsRefresh(sections)
        }
    }

    private func observePeerIdentityStore() {
        withObservationTracking {
            _ = peerIdentityStore.encryptionStatuses
            _ = peerIdentityStore.verifiedFingerprintsRevision
        } onChange: { [weak self] in
            guard self != nil else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.observePeerIdentityStore()
                    self.setNeedsRefresh(.mesh)
                }
            }
        }
    }

    /// Rebuilds the rows now. The geohash roster republishes only when
    /// membership or names change, so its recency order goes stale while the
    /// same people stay active; the people sheet calls this as it opens.
    func refreshNow() {
        dirtySections = []
        cachedGroupInviteCandidates = nil
        inboxSearchCacheVersion &+= 1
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
        let rawUnreadPeerIDs = conversations.unreadDirectRoutingPeerIDs()
        let groupNostrShortIDs: Set<String> = (sections.contains(.mesh) || sections.contains(.inbox))
            ? chatViewModel.groupNostrShortPeerIDs()
            : []
        let needsContactLookup = sections.contains(.mesh) || sections.contains(.recent) || sections.contains(.inbox)
        let favorites = needsContactLookup ? favoritesProvider() : [:]
        let blockLookup = needsContactLookup
            ? ContactBlockLookup(
                chatViewModel: chatViewModel,
                favorites: favorites,
                fingerprintForNoiseKey: cachedFingerprint(forNoiseKey:)
            )
            : nil
        let unreadPeerIDs: Set<PeerID>
        if let blockLookup, rawUnreadPeerIDs.contains(where: { !$0.isGroup }) {
            unreadPeerIDs = rawUnreadPeerIDs.filter { $0.isGroup || !blockLookup.isBlocked(peerID: $0) }
        } else {
            unreadPeerIDs = rawUnreadPeerIDs
        }

        let nextMeshRows: [MeshPeerRow]
        if sections.contains(.mesh), let blockLookup {
            let myPeerID = chatViewModel.meshService.myPeerID
            let built = allPeers.map { peer in
                let isMe = peer.peerID == myPeerID
                let fingerprint = isMe ? nil : chatViewModel.getFingerprint(for: peer.peerID)
                let isVerifiedFingerprint = fingerprint.map { peerIdentityStore.isVerified($0) } ?? false
                let verifiedBadge = !peer.isConnected && isVerifiedFingerprint
                // Vouched is subordinate to verified: never show both seals.
                let vouchedBadge = !isVerifiedFingerprint
                    && (fingerprint.map { chatViewModel.isVouchedFingerprint($0) } ?? false)
                let isMeshBlocked = !isMe && blockLookup.isMeshPeerBlocked(peer.peerID, fingerprint: fingerprint)
                let validNoiseKey = peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                    ? peer.noisePublicKey
                    : nil
                let isNostrBlocked = !isMe && blockLookup.isNostrBlocked(
                    peerID: peer.peerID,
                    noiseKey: validNoiseKey,
                    fingerprint: fingerprint,
                    peer: peer
                )
                let isNostrAvailable = !isMeshBlocked && !isNostrBlocked && (
                    peer.connectionState == .nostrAvailable
                        || (!isMe && chatViewModel.hasDirectNostrRoute(for: peer.peerID, precomputedGroupShortIDs: groupNostrShortIDs))
                )

                return MeshPeerRow(
                    peerID: peer.peerID,
                    displayName: isMe ? chatViewModel.nickname : peer.displayName,
                    isMe: isMe,
                    hasUnread: chatViewModel.hasUnreadMessages(for: peer.peerID, unreadPeerIDs: unreadPeerIDs),
                    isBlocked: isMeshBlocked,
                    isFavorite: peer.favoriteStatus?.isFavorite ?? false,
                    isConnected: peer.isConnected,
                    isReachable: peer.isReachable,
                    isNostrAvailable: isNostrAvailable,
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

        if sections.contains(.recent), let blockLookup {
            let built = buildRecentChatRows(
                meshRows: nextMeshRows,
                geohashPeople: nextGeohashPeople,
                unreadPeerIDs: unreadPeerIDs,
                blockLookup: blockLookup
            )
            if self.recentChatRows != built { self.recentChatRows = built }
        }

        if sections.contains(.inbox), let blockLookup {
            let built = buildInboxRows(
                meshRows: nextMeshRows,
                groupRows: nextGroupRows,
                unreadPeerIDs: unreadPeerIDs,
                groupNostrShortIDs: groupNostrShortIDs,
                favorites: favorites,
                blockLookup: blockLookup
            )
            if self.inboxRows != built {
                self.inboxRows = built
                inboxSearchCacheVersion &+= 1
            }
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
        groupNostrShortIDs: Set<String>,
        favorites: [Data: FavoritesPersistenceService.FavoriteRelationship],
        blockLookup: ContactBlockLookup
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

        var allPeersByPeerID: [PeerID: BitchatPeer] = [:]
        var allPeersByFingerprint: [String: BitchatPeer] = [:]
        allPeersByPeerID.reserveCapacity(allPeers.count)
        allPeersByFingerprint.reserveCapacity(allPeers.count)
        for peer in allPeers where peer.peerID != myPeerID {
            allPeersByPeerID[peer.peerID] = peer
            if let fp = chatViewModel.getFingerprint(for: peer.peerID) {
                allPeersByFingerprint[fp] = peer
            } else if peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                allPeersByFingerprint[cachedFingerprint(forNoiseKey: peer.noisePublicKey)] = peer
            }
        }

        // 2. Mutual favorites / invited friends (always shown in Inbox even before first message)
        var favoriteFingerprintByPeerID: [PeerID: String] = [:]
        for (noiseKey, rel) in favorites where rel.isFavorite {
            let peerID = PeerID(hexData: noiseKey)
            let validNoiseKey = noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                ? noiseKey
                : nil
            let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
            guard !blockLookup.isNostrPubkeyBlocked(rel.peerNostrPublicKey),
                  !blockLookup.isBlocked(
                      peerID: peerID,
                      noiseKey: validNoiseKey,
                      fingerprint: fingerprint,
                      peer: allPeersByFingerprint[fingerprint]
                  ) else { continue }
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
        if !chatViewModel.isStealthMode {
            for (noiseKey, route) in blockLookup.routes {
                let peerID = PeerID(hexData: noiseKey)
                let validNoiseKey = noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                    ? noiseKey
                    : nil
                let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
                guard !blockLookup.isNostrPubkeyBlocked(route.nostrPubkeyHex),
                      !blockLookup.isBlocked(
                          peerID: peerID,
                          noiseKey: validNoiseKey,
                          fingerprint: fingerprint,
                          peer: allPeersByFingerprint[fingerprint]
                      ) else { continue }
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
        }

        // 3. Any other direct conversations that have messages (e.g. mesh passerby or GeoDM)
        for summary in directSummaries {
            let peerID = summary.peerID
            let lastMsg = summary.lastMessage
            let fingerprint = summary.fingerprint ?? favoriteFingerprintByPeerID[peerID]
            let matchingPeer = allPeersByPeerID[peerID] ?? fingerprint.flatMap { allPeersByFingerprint[$0] }
            guard !blockLookup.isBlocked(
                peerID: peerID,
                fingerprint: fingerprint,
                peer: matchingPeer
            ) else { continue }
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
        unreadPeerIDs: Set<PeerID>,
        blockLookup: ContactBlockLookup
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
        // row: their GeoDM conversation is keyed by this channel's geohash
        // and the pubkey the roster lists.
        if case .location(let channel) = locationChannelsModel.selectedChannel {
            for person in geohashPeople {
                visibleIdentities.insert(PeerID(nostr_: person.id, geohash: channel.geohash).id)
            }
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
            let fingerprint = chatViewModel.getFingerprint(for: peerID)
            guard !blockLookup.isBlocked(peerID: peerID, fingerprint: fingerprint) else { continue }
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
        // `LocationPresenceStore.teleportedGeo` already stores lowercased pubkeys.
        let teleportedSet = locationPresenceStore.teleportedGeo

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

@MainActor
struct ContactBlockLookup {
    let chatViewModel: ChatViewModel
    let routes: [Data: NostrPeerRouteStore.Route]
    let fingerprintForNoiseKey: @MainActor (Data) -> String
    private let nostrHexesByNoiseKey: [Data: [String]]
    private let nostrHexesByFingerprint: [String: [String]]
    private let nostrHexesByShortPeerID: [PeerID: [String]]
    private let noiseKeyByVerifiedNostrHex: [String: Data]
    private let blockedFingerprints: Set<String>
    private let blockedNostrPubkeys: Set<String>

    init(
        chatViewModel: ChatViewModel,
        favorites: [Data: FavoritesPersistenceService.FavoriteRelationship],
        fingerprintForNoiseKey: @escaping @MainActor (Data) -> String
    ) {
        self.chatViewModel = chatViewModel
        self.routes = chatViewModel.nostrPeerRouteStore.routes
        self.fingerprintForNoiseKey = fingerprintForNoiseKey
        // Snapshot both block sets once per refresh pass (2 lock acquisitions
        // total instead of hundreds of per-peer `queue.sync` dispatches).
        let blockedFingerprints = chatViewModel.identityManager.blockAndTrustSnapshot().blockedFingerprints
        let blockedNostrPubkeys = chatViewModel.identityManager.getBlockedNostrPubkeys()
        self.blockedFingerprints = blockedFingerprints
        self.blockedNostrPubkeys = blockedNostrPubkeys

        guard !blockedFingerprints.isEmpty || !blockedNostrPubkeys.isEmpty else {
            self.nostrHexesByNoiseKey = [:]
            self.nostrHexesByFingerprint = [:]
            self.nostrHexesByShortPeerID = [:]
            self.noiseKeyByVerifiedNostrHex = [:]
            return
        }

        var byNoiseKey: [Data: [String]] = [:]
        var byFP: [String: [String]] = [:]
        var byShort: [PeerID: [String]] = [:]
        var noiseByHex: [String: Data] = [:]
        byNoiseKey.reserveCapacity(favorites.count)
        byFP.reserveCapacity(favorites.count)
        byShort.reserveCapacity(favorites.count)

        func appendBinding(noiseKey: Data, fingerprint: String, nostrHex: String) {
            if !(byNoiseKey[noiseKey]?.contains(nostrHex) ?? false) {
                byNoiseKey[noiseKey, default: []].append(nostrHex)
            }
            if !(byFP[fingerprint]?.contains(nostrHex) ?? false) {
                byFP[fingerprint, default: []].append(nostrHex)
            }
            if fingerprint.count >= 16 {
                let shortID = PeerID(str: String(fingerprint.prefix(16)))
                if !(byShort[shortID]?.contains(nostrHex) ?? false) {
                    byShort[shortID, default: []].append(nostrHex)
                }
            }
            if noiseByHex[nostrHex] == nil {
                noiseByHex[nostrHex] = noiseKey
            }
        }

        for (noiseKey, rel) in favorites {
            guard noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
                  let hex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey) else {
                continue
            }
            appendBinding(noiseKey: noiseKey, fingerprint: fingerprintForNoiseKey(noiseKey), nostrHex: hex)
        }

        for (noiseKey, route) in self.routes where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex),
               noiseByHex[hex] == nil {
                noiseByHex[hex] = noiseKey
            }
        }

        for group in chatViewModel.groupStore.groups {
            for member in group.members {
                guard let verified = chatViewModel.verifiedGroupMemberNostrBinding(for: member, in: group),
                      verified.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
                    continue
                }
                if let existingOwner = noiseByHex[verified.pubkeyHex],
                   existingOwner != verified.noisePublicKey {
                    continue
                }
                appendBinding(
                    noiseKey: verified.noisePublicKey,
                    fingerprint: member.fingerprint,
                    nostrHex: verified.pubkeyHex
                )
            }
        }

        self.nostrHexesByNoiseKey = byNoiseKey
        self.nostrHexesByFingerprint = byFP
        self.nostrHexesByShortPeerID = byShort
        self.noiseKeyByVerifiedNostrHex = noiseByHex
    }

    func isMeshPeerBlocked(_ peerID: PeerID, fingerprint: String? = nil) -> Bool {
        guard !blockedFingerprints.isEmpty else { return false }
        if let fingerprint, blockedFingerprints.contains(fingerprint) {
            return true
        }
        return chatViewModel.isPeerBlocked(peerID)
    }

    func isNostrPubkeyBlocked(_ rawPubkey: String?) -> Bool {
        guard !blockedNostrPubkeys.isEmpty,
              let hex = FavoritesPersistenceService.nostrPubkeyHex(from: rawPubkey) else {
            return false
        }
        return blockedNostrPubkeys.contains(hex)
    }

    func isNostrBlocked(
        peerID: PeerID,
        noiseKey: Data? = nil,
        fingerprint: String? = nil,
        peer: BitchatPeer? = nil
    ) -> Bool {
        guard !blockedNostrPubkeys.isEmpty else { return false }
        let resolvedPeer = peer ?? chatViewModel.getPeer(byID: peerID)
        let resolvedNoiseKey = resolveNoiseKey(peerID: peerID, noiseKey: noiseKey, peer: resolvedPeer)
        let resolvedFingerprint = fingerprint
            ?? resolvedNoiseKey.map { fingerprintForNoiseKey($0) }
            ?? chatViewModel.getFingerprint(for: peerID)
            ?? chatViewModel.resolveBlockTargetFingerprint(for: peerID)
        return isNostrBlockedResolved(
            peerID: peerID,
            resolvedNoiseKey: resolvedNoiseKey,
            resolvedFingerprint: resolvedFingerprint,
            resolvedPeer: resolvedPeer
        )
    }

    func isBlocked(
        peerID: PeerID,
        noiseKey: Data? = nil,
        fingerprint: String? = nil,
        peer: BitchatPeer? = nil
    ) -> Bool {
        guard !peerID.isGroup else { return false }
        let hasFingerprintBlocks = !blockedFingerprints.isEmpty
        let hasNostrBlocks = !blockedNostrPubkeys.isEmpty
        guard hasFingerprintBlocks || hasNostrBlocks else { return false }
        if hasFingerprintBlocks && isMeshPeerBlocked(peerID, fingerprint: fingerprint) {
            return true
        }
        let resolvedPeer = peer ?? chatViewModel.getPeer(byID: peerID)
        let resolvedNoiseKey = resolveNoiseKey(peerID: peerID, noiseKey: noiseKey, peer: resolvedPeer)
        let resolvedFingerprint = fingerprint
            ?? resolvedNoiseKey.map { fingerprintForNoiseKey($0) }
            ?? chatViewModel.getFingerprint(for: peerID)
            ?? chatViewModel.resolveBlockTargetFingerprint(for: peerID)
        if hasFingerprintBlocks,
           let resolvedFingerprint,
           blockedFingerprints.contains(resolvedFingerprint) {
            return true
        }
        guard hasNostrBlocks else { return false }
        return isNostrBlockedResolved(
            peerID: peerID,
            resolvedNoiseKey: resolvedNoiseKey,
            resolvedFingerprint: resolvedFingerprint,
            resolvedPeer: resolvedPeer
        )
    }

    private func isNostrBlockedResolved(
        peerID: PeerID,
        resolvedNoiseKey: Data?,
        resolvedFingerprint: String?,
        resolvedPeer: BitchatPeer?
    ) -> Bool {
        guard !blockedNostrPubkeys.isEmpty else { return false }
        if isNostrPubkeyBlocked(resolvedPeer?.reachableNostrPublicKey) {
            return true
        }

        if let resolvedNoiseKey {
            if let boundHexes = nostrHexesByNoiseKey[resolvedNoiseKey],
               boundHexes.contains(where: { blockedNostrPubkeys.contains($0) }) {
                return true
            }
            if let routeHex = routes[resolvedNoiseKey]?.nostrPubkeyHex,
               isNostrPubkeyBlocked(routeHex) {
                return true
            }
        }

        if let resolvedFingerprint {
            if let boundHexes = nostrHexesByFingerprint[resolvedFingerprint],
               boundHexes.contains(where: { blockedNostrPubkeys.contains($0) }) {
                return true
            }
            if let routeHex = chatViewModel.nostrPeerRouteStore.route(forFingerprint: resolvedFingerprint)?.nostrPubkeyHex,
               isNostrPubkeyBlocked(routeHex) {
                return true
            }
        }

        if resolvedNoiseKey == nil,
           resolvedFingerprint == nil,
           peerID.prefix == .empty,
           peerID.isShort {
            if let boundHexes = nostrHexesByShortPeerID[peerID],
               boundHexes.contains(where: { blockedNostrPubkeys.contains($0) }) {
                return true
            }
            if let routeHex = chatViewModel.nostrPeerRouteStore.route(forPeerID: peerID)?.nostrPubkeyHex,
               isNostrPubkeyBlocked(routeHex) {
                return true
            }
        }

        if peerID.isGeoDM {
            if let mapped = chatViewModel.fullNostrHex(forSenderPeerID: peerID) {
                return isNostrPubkeyBlocked(mapped)
            }
            return blockedNostrPubkeys.contains {
                PeerID(nostr_: $0) == peerID
            }
        }

        return false
    }
    private func resolveNoiseKey(
        peerID: PeerID,
        noiseKey: Data?,
        peer: BitchatPeer?
    ) -> Data? {
        if let noiseKey, noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return noiseKey
        }
        if let peer, peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return peer.noisePublicKey
        }
        if (peerID.prefix == .empty || peerID.prefix == .noise),
           peerID.isNoiseKeyHex,
           let key = peerID.noiseKey,
           key.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return key
        }
        if peerID.isGeoDM {
            if let accountKey = chatViewModel.accountDMNoiseKey(for: peerID),
               accountKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return accountKey
            }
            if chatViewModel.geoDMGeohashByPeerID[peerID] == nil,
               let mapped = chatViewModel.fullNostrHex(forSenderPeerID: peerID),
               let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
               NostrPeerInteropStore.shared.accountDMMode(for: peerID, mappedPubkey: hex, geohash: nil) != nil,
               let verifiedNoiseKey = noiseKeyByVerifiedNostrHex[hex] {
                return verifiedNoiseKey
            }
        }
        if peerID.prefix == .empty,
           peerID.isShort,
           let offlineKey = chatViewModel.knownOfflineNoiseKey(forShortPeerID: peerID),
           offlineKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return offlineKey
        }
        return nil
    }
}
