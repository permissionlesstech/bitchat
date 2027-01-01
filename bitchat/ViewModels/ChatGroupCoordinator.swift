import BitFoundation
import BitLogger
import Foundation

@MainActor
protocol ChatGroupNoiseSessionProviding: AnyObject {
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool
    func triggerHandshake(with peerID: PeerID)
}

extension ChatViewModel: ChatGroupNoiseSessionProviding {}

/// Owns group membership and applies roster changes. Delivery, key replay and
/// inbound buffering have independent state, coordinated here on the main actor.
@MainActor
final class ChatGroupCoordinator {
    nonisolated static let bufferedMessageTTLSeconds: TimeInterval = 60
    typealias RetryScheduler = (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never>

    private weak var context: (any ChatGroupContext)?
    private let now: () -> Date
    private let scheduleRetry: RetryScheduler
    private let keyDelivery: GroupKeyDelivery
    private let crewRadarStore: CrewRadarStore
    private var wipeGeneration: UInt64 = 0

    private lazy var messages = GroupMessageDelivery(
        context: context,
        scheduleRetry: scheduleRetry,
        crewRadarStore: crewRadarStore,
        requestFlush: { [weak self] now in self?.flushPendingNostrDeliveries(now: now) }
    )
    private lazy var inbox = GroupMessageInbox(
        context: context,
        now: now,
        crewRadarStore: crewRadarStore,
        onRouteLearned: { [weak self] in self?.flushPendingNostrDeliveries() }
    )

    init(
        context: any ChatGroupContext,
        now: @escaping () -> Date = Date.init,
        scheduleRetry: @escaping RetryScheduler = { delay, action in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                action()
            }
        },
        crewRadarStore: CrewRadarStore? = nil
    ) {
        self.context = context
        self.now = now
        self.scheduleRetry = scheduleRetry
        self.keyDelivery = GroupKeyDelivery(context: context, now: now, scheduleRetry: scheduleRetry)
        self.crewRadarStore = crewRadarStore ?? .shared
    }

    func didDisconnectNostrRelay() {
        keyDelivery.didDisconnectNostrRelay()
    }

    func resetForPanic() {
        wipeGeneration &+= 1
        keyDelivery.didDisconnectNostrRelay()
        inbox.resetForPanic()
        messages.resetForPanic()
    }

    // MARK: - Commands

    func createGroup(named rawName: String) -> CommandResult {
        let name = rawName.trimmed
        guard !name.isEmpty else {
            return .error(message: String(localized: "system.group.usage_create", comment: "Usage hint for /group create"))
        }
        guard name.count <= BitchatGroup.maxNameLength,
              name.utf8.count <= BitchatGroup.maxNameUTF8Bytes else {
            return .error(message: String(localized: "system.group.name_too_long", comment: "Error when a group name exceeds the length cap"))
        }

        guard let context else {
            return .error(message: String(localized: "system.group.identity_unavailable", comment: "Error when the local identity is not ready for group operations"))
        }
        let myFingerprint = context.myNoiseFingerprint()
        let mySigningKey = context.mySigningPublicKey()
        guard !myFingerprint.isEmpty, mySigningKey.count == 32 else {
            return .error(message: String(localized: "system.group.identity_unavailable", comment: "Error when the local identity is not ready for group operations"))
        }

        let creator = GroupMember(
            fingerprint: myFingerprint,
            signingKey: mySigningKey,
            nickname: context.nickname,
            nostrPubkeyHex: context.isStealthMode ? nil : context.myNostrPubkeyHex()
        )
        guard let group = context.groupStore.createGroup(named: name, creator: creator) else {
            return .error(message: String(localized: "system.group.create_failed", comment: "Error when group creation fails"))
        }

        context.startPrivateChat(with: group.peerID)
        return .success(message: String(
            format: String(localized: "system.group.created", comment: "System message after creating a group; placeholder is the group name"),
            locale: .current,
            name
        ))
    }

    func inviteMember(nickname rawNickname: String) -> CommandResult {
        let nickname = normalizedNickname(rawNickname)
        guard !nickname.isEmpty else {
            return .error(message: String(localized: "system.group.usage_invite", comment: "Usage hint for /group invite"))
        }
        guard let context, let group = selectedGroup() else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        guard group.isAdmin(fingerprint: context.myNoiseFingerprint()) else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        guard let peerID = context.getPeerIDForNickname(nickname) else {
            return .error(message: String(
                format: String(localized: "system.group.peer_not_found", comment: "Error when the invitee nickname is unknown; placeholder is the nickname"),
                locale: .current,
                nickname
            ))
        }
        return inviteResolvedPeer(
            peerID,
            into: group,
            displayName: nickname,
            memberNickname: context.peerNickname(for: peerID) ?? nickname,
            meshPeerResolver: { _ in context.isPeerConnected(peerID) ? peerID : nil }
        )
    }

    /// Creator-side removal: rotates the group key (epoch + 1) and sends the
    /// new state to every remaining member so the removed member's key stops
    /// decrypting future traffic.
    func removeMember(nickname rawNickname: String) -> CommandResult {
        let nickname = normalizedNickname(rawNickname)
        guard !nickname.isEmpty else {
            return .error(message: String(localized: "system.group.usage_remove", comment: "Usage hint for /group remove"))
        }
        guard let context, let group = selectedGroup() else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        guard group.isAdmin(fingerprint: context.myNoiseFingerprint()) else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        guard let member = group.members.first(where: { $0.nickname.caseInsensitiveCompare(nickname) == .orderedSame }) else {
            return .error(message: String(
                format: String(localized: "system.group.member_not_found", comment: "Error when the member to remove is not in the roster; placeholder is the nickname"),
                locale: .current,
                nickname
            ))
        }
        return removeResolvedMember(member, from: group)
    }

    func leaveGroup() -> CommandResult {
        guard let group = selectedGroup() else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        return performLeaveGroup(group, closeChatAlways: true)
    }

    func listGroups() -> CommandResult {
        guard let context else {
            return .success(message: String(localized: "system.group.none", comment: "System message when the user is in no groups"))
        }
        let groups = context.groupStore.groups
        guard !groups.isEmpty else {
            return .success(message: String(localized: "system.group.none", comment: "System message when the user is in no groups"))
        }
        let myFingerprint = context.myNoiseFingerprint()
        let lines = groups.map { group -> String in
            let role = group.creatorFingerprint == myFingerprint ? " (creator)" : ""
            return "#\(group.name)\(role) — \(group.members.count)/\(BitchatGroup.maxMembers)"
        }
        return .success(message: String(localized: "system.group.list_header", comment: "Header line for the /group list output") + "\n" + lines.joined(separator: "\n"))
    }

    // MARK: - Message delivery

    func sendGroupMessage(_ content: String, to groupPeerID: PeerID) {
        messages.sendGroupMessage(content, to: groupPeerID)
    }

    func sendCrewLocationBeacon(_ beacon: CrewLocationBeacon, to groupPeerID: PeerID) {
        messages.sendCrewLocationBeacon(beacon, to: groupPeerID)
    }

    func sendCrewCheckIn(
        _ status: CrewCheckInStatus,
        location: CrewLocationBeacon? = nil,
        to groupPeerID: PeerID
    ) {
        messages.sendCrewCheckIn(status, location: location, to: groupPeerID)
    }

    func flushPendingMeshDeliveries(now: Date = Date()) {
        messages.flushPendingMeshDeliveries(now: now)
    }

    /// Replaying invitations may teach us new routes. Offer current keys before
    /// retrying chat so a returning member can open the queued messages.
    func flushPendingNostrDeliveries(now: Date = Date()) {
        inbox.drainMessagesAwaitingMembership()
        keyDelivery.flushPendingNostrKeyDeliveries()
        messages.flushPendingNostrDeliveries(now: now)
    }

    /// Refreshes all stored group rosters with any Nostr pubkeys now known via
    /// local favorites or our own Nostr identity, then flushes any queued
    /// group deliveries that just became Nostr-routable.
    func refreshMemberNostrRoutingFromFavorites() {
        guard let context else { return }
        var anyUpdated = false
        for group in context.groupStore.groups {
            var updates: [String: String] = [:]
            for member in group.members {
                if let hex = context.nostrPubkeyHex(forFingerprint: member.fingerprint) {
                    updates[member.fingerprint] = hex
                }
            }
            if context.groupStore.updateMemberNostrPubkeys(
                groupID: group.groupID,
                updates: updates,
                overwriteExisting: true
            ) {
                anyUpdated = true
            }
        }
        if anyUpdated {
            flushPendingNostrDeliveries()
        }
    }

    // MARK: - Direct UI Intents

    /// Creates a group and invites initial members in one step for native UI flows.
    /// The create sheet closes on success, so a failed invite is shown in the new group chat.
    func createGroup(named rawName: String, initialMemberPeerIDs: [PeerID]) -> CommandResult {
        let createResult = createGroup(named: rawName)
        guard case .success = createResult, let context, let group = selectedGroup() else {
            return createResult
        }
        for peerID in initialMemberPeerIDs {
            if case .error(let message) = inviteMember(peerID: peerID, into: group.peerID) {
                context.addLocalPrivateSystemMessage(message, to: group.peerID)
            }
        }
        return createResult
    }

    func inviteMember(peerID: PeerID, into groupPeerID: PeerID) -> CommandResult {
        guard let context, let group = context.groupStore.group(for: groupPeerID) else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        guard group.isAdmin(fingerprint: context.myNoiseFingerprint()) else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        let displayName = context.peerNickname(for: peerID) ?? peerID.id
        return inviteResolvedPeer(
            peerID,
            into: group,
            displayName: displayName,
            memberNickname: displayName,
            meshPeerResolver: { fingerprint in context.connectedPeerID(forFingerprint: fingerprint) }
        )
    }

    func removeMember(fingerprint: String, from groupPeerID: PeerID) -> CommandResult {
        guard let context, let group = context.groupStore.group(for: groupPeerID) else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        guard group.isAdmin(fingerprint: context.myNoiseFingerprint()) else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        guard let member = group.members.first(where: { $0.fingerprint == fingerprint }) else {
            return .error(message: String(localized: "system.group.member_not_found", comment: "Error when the member to remove is not in the roster"))
        }
        return removeResolvedMember(member, from: group)
    }

    /// Promotes a roster member to co-admin and distributes a newly signed state update.
    func promoteCoAdmin(fingerprint: String, in groupPeerID: PeerID) -> Bool {
        guard let context,
              let group = context.groupStore.group(for: groupPeerID),
              group.isAdmin(fingerprint: context.myNoiseFingerprint()),
              group.isMember(fingerprint: fingerprint),
              !group.isAdmin(fingerprint: fingerprint) else {
            return false
        }
        var admins = group.adminFingerprints
        admins.append(fingerprint)
        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        guard let (rotated, newKey) = context.groupStore.rotateKey(
            groupID: group.groupID,
            members: enrichedRoutingMembers(group.members, preserving: group.members, forGroupID: group.groupID),
            adminFingerprints: admins
        ) else { return false }
        return keyDelivery.distributeRotation(for: rotated, key: newKey, change: .roles)
    }

    /// Demotes a co-admin (cannot demote the founder) and distributes an epoch rotation.
    func demoteCoAdmin(fingerprint: String, in groupPeerID: PeerID) -> Bool {
        guard let context,
              let group = context.groupStore.group(for: groupPeerID),
              group.isAdmin(fingerprint: context.myNoiseFingerprint()),
              fingerprint != group.creatorFingerprint,
              group.adminFingerprints.contains(fingerprint) else {
            return false
        }
        let admins = group.adminFingerprints.filter { $0 != fingerprint }
        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        guard let (rotated, newKey) = context.groupStore.rotateKey(
            groupID: group.groupID,
            members: enrichedRoutingMembers(group.members, preserving: group.members, forGroupID: group.groupID),
            adminFingerprints: admins
        ) else { return false }
        return keyDelivery.distributeRotation(for: rotated, key: newKey, change: .roles)
    }

    func leaveGroup(peerID groupPeerID: PeerID) -> CommandResult {
        guard let context, let group = context.groupStore.group(for: groupPeerID) else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        return performLeaveGroup(group, closeChatAlways: false)
    }

    private func inviteResolvedPeer(
        _ peerID: PeerID,
        into group: BitchatGroup,
        displayName: String,
        memberNickname: String,
        meshPeerResolver: (String) -> PeerID?
    ) -> CommandResult {
        guard let context, let identity = context.cryptoIdentity(for: peerID) else {
            return .error(message: String(
                format: String(localized: "system.group.peer_identity_unknown", comment: "Error when the invitee's verified identity is unavailable; placeholder is the nickname"),
                locale: .current,
                displayName
            ))
        }
        let meshPeerID = meshPeerResolver(identity.fingerprint)
        let nostrPeerID = context.nostrReachablePeerID(forFingerprint: identity.fingerprint)
        let nostrPubkeyHex = context.nostrPubkeyHex(forFingerprint: identity.fingerprint)
        guard meshPeerID != nil || nostrPeerID != nil || nostrPubkeyHex != nil else {
            return .error(message: String(
                format: String(localized: "system.group.peer_not_connected", comment: "Error when the invitee is not connected over mesh; placeholder is the nickname"),
                locale: .current,
                displayName
            ))
        }
        guard !group.isMember(fingerprint: identity.fingerprint) else {
            return .error(message: String(
                format: String(localized: "system.group.already_member", comment: "Error when the invitee is already a member; placeholder is the nickname"),
                locale: .current,
                displayName
            ))
        }
        guard group.members.count < BitchatGroup.maxMembers else {
            return .error(message: String(
                format: String(localized: "system.group.full", comment: "Error when the group is at the member cap; placeholder is the cap"),
                locale: .current,
                "\(BitchatGroup.maxMembers)"
            ))
        }

        let newMember = GroupMember(
            fingerprint: identity.fingerprint,
            signingKey: identity.signingKey,
            nickname: memberNickname,
            nostrPubkeyHex: nostrPubkeyHex
        )
        // Rotate the key (epoch + 1) on every roster change, not just removals.
        // A monotonically increasing epoch per roster gives the receiver a
        // strict ordering: two out-of-order invite states can no longer share
        // an epoch and last-writer-wins a just-added member back out.
        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        let members = enrichedRoutingMembers(
            group.members + [newMember],
            preserving: group.members,
            forGroupID: group.groupID
        )
        guard let (updated, key) = context.groupStore.rotateKey(groupID: group.groupID, members: members),
              keyDelivery.distributeRotation(for: updated, key: key, change: .invite(newMember, meshPeerID: meshPeerID)) else {
            return .error(message: String(localized: "system.group.invite_failed", comment: "Error when building or signing a group invite fails"))
        }

        return .success(message: String(
            format: String(localized: "system.group.invited", comment: "System message after inviting someone; placeholders are the nickname and the group name"),
            locale: .current,
            displayName,
            updated.name
        ))
    }

    private func removeResolvedMember(_ member: GroupMember, from group: BitchatGroup) -> CommandResult {
        guard let context else {
            return .error(message: String(localized: "system.group.rotate_failed", comment: "Error when rotating the group key fails"))
        }
        guard member.fingerprint != group.creatorFingerprint else {
            return .error(message: String(localized: "system.group.cannot_remove_creator", comment: "Error when the creator tries to remove themselves"))
        }
        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        let verifiedRemovedNostrPubkeyHex = context.keyDeliveryNostrPubkeyHex(for: member, inGroup: group.groupID)
        let remaining = enrichedRoutingMembers(
            group.members.filter { $0.fingerprint != member.fingerprint },
            preserving: group.members,
            forGroupID: group.groupID
        )
        guard let (rotated, newKey) = context.groupStore.rotateKey(groupID: group.groupID, members: remaining),
              keyDelivery.distributeRotation(
                  for: rotated,
                  key: newKey,
                  change: .remove(member, verifiedNostrPubkeyHex: verifiedRemovedNostrPubkeyHex)
              ) else {
            return .error(message: String(localized: "system.group.rotate_failed", comment: "Error when rotating the group key fails"))
        }
        return .success(message: String(
            format: String(localized: "system.group.removed_member", comment: "System message after removing a member and rotating the key; placeholder is the nickname"),
            locale: .current,
            member.nickname
        ))
    }

    private func performLeaveGroup(_ group: BitchatGroup, closeChatAlways: Bool) -> CommandResult {
        teardownLocalGroupState(group, closeChatAlways: closeChatAlways)
        return .success(message: String(
            format: String(localized: "system.group.left", comment: "System message after leaving a group; placeholder is the group name"),
            locale: .current,
            group.name
        ))
    }

    private func teardownLocalGroupState(
        _ group: BitchatGroup,
        throughRemovalEpoch removalEpoch: UInt32? = nil,
        namingAdmins removalAdmins: [String]? = nil,
        closeChatAlways: Bool = false
    ) {
        guard let context else { return }
        context.cancelOutgoingMediaSends(forPeerID: group.peerID)
        // Close the chat window first so any confirmation message doesn't
        // resurrect the conversation we're about to remove.
        if closeChatAlways || context.selectedPrivateChatPeer == group.peerID {
            context.endPrivateChat()
        }
        context.removePrivateChat(group.peerID)
        context.groupOutboxStore?.removeGroup(withID: group.groupID)
        if let removalEpoch {
            context.groupStore.removeGroup(withID: group.groupID, throughEpoch: removalEpoch, namingAdmins: removalAdmins)
        } else {
            context.groupStore.removeGroup(withID: group.groupID)
        }
        keyDelivery.removeGroup(group.groupID)
        inbox.removeGroup(group.groupID)
        crewRadarStore.removeGroup(group.groupID)
        PTTSettings.clearChatAutoListenPolicies(forKeys: [group.peerID.id])
    }

    // MARK: - BLE Reconnect Key Replay & Sync

    func hasBufferedGroupMessagesAwaitingAdmin(fingerprint: String) -> Bool {
        inbox.hasBufferedGroupMessagesAwaitingAdmin(fingerprint: fingerprint)
    }

    func adminFingerprintsAwaitingKeySync(matchingShortPeerID peerID: PeerID) -> [String] {
        inbox.adminFingerprintsAwaitingKeySync(matchingShortPeerID: peerID)
    }

    /// Invoked when an offline BLE peer comes back into range and completes Noise
    /// authentication: replays any durable pending `groupInvite` / `groupKeyUpdate`
    /// owed to that member, and requests key sync if that peer is an admin for a
    /// group where we hold buffered newer-epoch messages.
    func replayPendingGroupKeyUpdates(forFingerprint fingerprint: String, peerID: PeerID) {
        guard let context,
              !fingerprint.isEmpty,
              !context.isFingerprintBlocked(fingerprint) else {
            return
        }
        if let liveFP = context.meshFingerprint(for: peerID), liveFP != fingerprint {
            return
        }
        if let sessionProvider = context as? any ChatGroupNoiseSessionProviding,
           !sessionProvider.hasEstablishedNoiseSession(with: peerID) {
            if context.groupStore.hasPendingKeyDeliveries(forMemberFingerprint: fingerprint)
                || hasBufferedGroupMessagesAwaitingAdmin(fingerprint: fingerprint) {
                sessionProvider.triggerHandshake(with: peerID)
            }
            return
        }

        keyDelivery.replayPendingUpdates(forFingerprint: fingerprint, peerID: peerID)
        inbox.requestMissingKeys(from: fingerprint, peerID: peerID)
    }

    // MARK: - Receiving

    @discardableResult
    func handleGroupMessagePayload(_ payload: Data, timestamp messageTimestamp: Date, viaNostr: Bool = false) -> Bool {
        inbox.handleGroupMessagePayload(payload, timestamp: messageTimestamp, viaNostr: viaNostr)
    }

    /// Accepts creator-signed group state arriving as an invite. The Noise
    /// session peer must BE the creator, the signature must verify against
    /// the creator key pinned in the roster, and we must be in the roster.
    /// For a group we already hold, the creator must be the stored one.
    func handleGroupInvitePayload(from peerID: PeerID, payload: Data) {
        handleGroupStatePayload(from: peerID, payload: payload, isInvite: true)
    }

    /// Accepts creator-signed state updates (rotation/roster), or an
    /// authenticated member key-sync request when we are an admin. A state from
    /// an authorized admin whose roster no longer includes us means we were
    /// removed: drop the group.
    func handleGroupKeyUpdatePayload(from peerID: PeerID, payload: Data) {
        handleGroupStatePayload(from: peerID, payload: payload, isInvite: false)
    }

    private func handleGroupStatePayload(from peerID: PeerID, payload: Data, isInvite: Bool) {
        guard let context else { return }
        let store = context.groupStore
        guard store.hasCompleteRosterState else {
            let generation = wipeGeneration
            Task { @MainActor [weak self] in
                guard await store.waitForInboundState(),
                      let self,
                      self.context != nil,
                      self.wipeGeneration == generation else { return }
                self.handleGroupStatePayload(from: peerID, payload: payload, isInvite: isInvite)
            }
            return
        }
        if !isInvite, let syncRequest = GroupKeySyncRequestPayload.decode(payload) {
            keyDelivery.handleGroupKeySyncRequest(syncRequest, from: peerID)
        } else {
            applyGroupState(from: peerID, payload: payload, isInvite: isInvite)
        }
    }
}

private extension ChatGroupCoordinator {
    func normalizedNickname(_ raw: String) -> String {
        let trimmed = raw.trimmed
        return trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
    }

    func enrichedRoutingMembers(
        _ members: [GroupMember],
        preserving existing: [GroupMember] = [],
        forGroupID groupID: Data? = nil
    ) -> [GroupMember] {
        guard let context else { return members }
        let myFingerprint = context.myNoiseFingerprint()
        let existingPubkeys = Dictionary(
            existing.compactMap { member -> (String, String)? in
                guard let hex = FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex) else { return nil }
                return (member.fingerprint, hex)
            },
            uniquingKeysWith: { first, _ in first }
        )
        return members.map { member in
            var copy = member
            if member.fingerprint == myFingerprint {
                copy.nostrPubkeyHex = context.isStealthMode
                    ? nil
                    : (context.myNostrPubkeyHex() ?? copy.nostrPubkeyHex ?? existingPubkeys[member.fingerprint])
            } else if let known = context.nostrPubkeyHex(forFingerprint: member.fingerprint) {
                copy.nostrPubkeyHex = known
            } else if let groupID,
                      let verified = context.groupStore.verifiedMemberNostrPubkeyHex(inGroup: groupID, member: copy) {
                copy.nostrPubkeyHex = verified
            } else if copy.nostrPubkeyHex == nil, let preserved = existingPubkeys[member.fingerprint] {
                copy.nostrPubkeyHex = preserved
            }
            return copy
        }
    }

    func selectedGroup() -> BitchatGroup? {
        guard let context, let selected = context.selectedPrivateChatPeer, selected.isGroup else { return nil }
        return context.groupStore.group(for: selected)
    }

    /// Who a group state says the admins and the members are, in a fixed
    /// order: the admins, then every member with its signing key. The rest
    /// of a state gives no one a role, and a copy can differ in it: every
    /// device adds the Nostr keys it knows to the roster it stores.
    func rolesAndMembers(of group: BitchatGroup) -> [String] {
        let admins = group.adminFingerprints.sorted()
        let members = group.members.sorted { $0.fingerprint < $1.fingerprint }
        return [String(admins.count)] + admins + members.flatMap { [$0.fingerprint, $0.signingKey.hexEncodedString()] }
    }

    func applyGroupState(from peerID: PeerID, payload: Data, isInvite: Bool) {
        guard let context else { return }
        guard let state = GroupStatePayload.decode(payload) else {
            SecureLogger.warning("Malformed group state payload from \(peerID.id.prefix(8))…", category: .security)
            return
        }
        let existing = context.groupStore.group(withID: state.groupID)
        // Resolve the authenticated sender's Noise fingerprint over BLE or Nostr.
        // `senderKnownFromStoredRosterOnly` is set when nothing but the stored
        // roster ties the sender's Nostr key to that fingerprint.
        var senderKnownFromStoredRosterOnly = false
        let senderFingerprint: String? = {
            if let direct = context.meshFingerprint(for: peerID) {
                return direct
            }
            if let existing,
               let senderNostrHex = context.senderNostrPubkeyHex(for: peerID)?.lowercased() {
                // A signer names its own Nostr key in the state it signs, and
                // the signature check below ties that entry to the signing key
                // stored for the signer. The stored roster cannot do that: any
                // admin writes it, also the entries of the creator and of the
                // other admins. So when the state names a Nostr key for its
                // signer, only that key may have sent it.
                if let named = state.members.first(where: { $0.fingerprint == state.signerFingerprint })?.nostrPubkeyHex {
                    return named.lowercased() == senderNostrHex ? state.signerFingerprint : nil
                }
                if let matchedAdmin = existing.members.first(where: {
                    existing.isAdmin(fingerprint: $0.fingerprint)
                        && $0.nostrPubkeyHex?.lowercased() == senderNostrHex
                }) {
                    senderKnownFromStoredRosterOnly = true
                    return matchedAdmin.fingerprint
                }
            }
            return nil
        }()

        // For an existing group, require the authenticated sender to be an admin
        // pinned in the STORED group AND match `state.signerFingerprint`.
        // For a brand-new invite, require `senderFingerprint == state.signerFingerprint`
        // (creator or co-admin listed in the signed invite).
        let authorizedAdmins: Set<String>? = existing.map { Set($0.adminFingerprints).union([$0.creatorFingerprint]) }
        guard let senderFingerprint,
              senderFingerprint == state.signerFingerprint,
              (authorizedAdmins?.contains(senderFingerprint) ?? (senderFingerprint == state.creatorFingerprint || state.adminFingerprints.contains(senderFingerprint))) else {
            SecureLogger.warning("Dropping group state from unauthorized sender \(peerID.id.prefix(8))…", category: .security)
            return
        }
        guard !context.isFingerprintBlocked(senderFingerprint) else {
            SecureLogger.warning("Dropping group state from blocked sender \(senderFingerprint.prefix(8))…", category: .security)
            return
        }
        // A state that removed this device leaves its admins on record, and
        // only one of them brings the group back, as only one of them could
        // change the group while it was stored. Without that, a state that
        // names its own signer as an admin would pass as a new group: an
        // admin removed by the same state could undo the removal by sending
        // its old state again, or a new one.
        if existing == nil,
           let adminsAtRemoval = context.groupStore.adminsNamedAtRemoval(fromGroupID: state.groupID),
           !adminsAtRemoval.contains(senderFingerprint) {
            SecureLogger.warning(
                "Dropping group state from \(senderFingerprint.prefix(8))…: the state that removed this device from the group does not name it as an admin",
                category: .security
            )
            return
        }
        let trimmedName = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              trimmedName.count <= BitchatGroup.maxNameLength,
              state.name.utf8.count <= BitchatGroup.maxNameUTF8Bytes else {
            SecureLogger.warning("Dropping group state with invalid name length (\(state.name.count) chars, \(state.name.utf8.count) bytes) from \(peerID.id.prefix(8))…", category: .security)
            return
        }
        let pinnedSignerSigningKey: Data?
        if let existing {
            guard let storedSigner = existing.members.first(where: { $0.fingerprint == state.signerFingerprint }) else {
                SecureLogger.warning("Dropping group state whose signer \(state.signerFingerprint.prefix(8))… is not in the stored roster", category: .security)
                return
            }
            pinnedSignerSigningKey = storedSigner.signingKey
        } else {
            pinnedSignerSigningKey = nil
        }
        guard state.verifyAuthorizedSignature(
            authorizedAdmins: authorizedAdmins,
            pinnedSignerSigningKey: pinnedSignerSigningKey
        ) else {
            SecureLogger.warning("Dropping group state with invalid admin signature", category: .security)
            return
        }

        let myFingerprint = context.myNoiseFingerprint()
        // This device as the record of signers names an admin: under its own
        // signing key, whatever key a state gives for its fingerprint.
        let myAdminID = GroupStore.StateLineage.adminID(
            fingerprint: myFingerprint,
            signingKey: context.mySigningPublicKey()
        )
        var replacesFormerAdminState = false
        var saysWhatTheStoredStateSays = true

        if let existing {
            // A group keeps the creator it was created with. The checks above
            // only prove the sender is the creator the state names — anyone
            // passes them by naming themselves and self-signing — so pin the
            // creator's fingerprint AND signing key to the stored group.
            // Both existing-group checks run before the removal branch, which
            // drops the group without ever reaching `upsert`'s own pin.
            guard existing.hasSameCreator(as: state.asGroup) else {
                SecureLogger.warning(
                    "Dropping group state claiming creator \(state.creatorFingerprint.prefix(8))… for a group created by \(existing.creatorFingerprint.prefix(8))…",
                    category: .security
                )
                return
            }
            let isCreatorsState = state.signerFingerprint == existing.creatorFingerprint
            // Pin every existing member's Ed25519 signing key across updates so a
            // rogue co-admin cannot replace another member's or co-admin's signing
            // key to forge messages/SOS pins or retain admin control after removal.
            // The creator can correct a key: a co-admin can take a member out and
            // put it back under another key, and the creator's state must still
            // replace that one.
            guard isCreatorsState || existing.preservesExistingMemberSigningKeys(in: state.asGroup) else {
                SecureLogger.warning(
                    "Dropping group state for \(state.groupID.hexEncodedString().prefix(8))…: existing member signing key changed",
                    category: .security
                )
                return
            }
            // A removal-notice payload (`removalNoticeKey`) is only valid for a
            // member removed from `state.members`. Drop it here for everyone
            // else, before it can say anything about who signed the group's
            // states, take part in equal-epoch tie-breaking, or overwrite a
            // live group key.
            let isRemovalNotice = state.key == GroupStatePayload.removalNoticeKey
            guard !isRemovalNotice || !state.members.contains(where: { $0.fingerprint == myFingerprint }) else {
                SecureLogger.warning(
                    "Dropping removal-notice group state for \(state.groupID.hexEncodedString().prefix(8))…: local member is still in roster",
                    category: .security
                )
                return
            }
            // The creator's word on who is an admin is final. A state the
            // creator signs replaces the stored one, also from a lower epoch
            // or against a smaller key, when the stored one comes from a
            // signer that the creator's state does not name as an admin. An
            // admin the creator removed or demoted can therefore not keep
            // members on a state of its own by signing far ahead or by
            // choosing its key. Nor by signing as an admin the creator
            // keeps, under a signing key that it gave that admin's
            // fingerprint in a state of its own: the creator's state names
            // its admins under the signing keys it gives for them. Every
            // other state keeps the order below, which deployed versions
            // share.
            let storedStateStands = !isCreatorsState
                || context.groupStore.stateLineage(forGroupID: existing.groupID)?.stands(
                    againstCreatorStateAt: state.epoch,
                    naming: GroupStore.StateLineage.adminIDs(namedBy: state.asGroup),
                    localSigner: myAdminID
                ) != false
            // Replacing it takes proof that the creator sent the state: a
            // sender this device knows by itself, or the creator's own Nostr
            // key in the state it signed. The stored roster is no proof. The
            // admin in question may have written the creator's entry there,
            // and that admin holds states the creator signed, such as the
            // notice of its own removal, whose key it knows.
            guard storedStateStands || !senderKnownFromStoredRosterOnly else {
                SecureLogger.warning(
                    "Dropping group state signed by the creator (epoch \(state.epoch), current \(existing.epoch)): only the stored roster names its sender, and the stored state comes from an admin it does not name",
                    category: .security
                )
                return
            }
            replacesFormerAdminState = !storedStateStands
            // The stored state can also stand against the creator's state.
            // Note that, so that an older state from the creator, which
            // arrives late, does not replace it.
            if isCreatorsState, storedStateStands {
                context.groupStore.noteCreatorState(state.asGroup)
            }
            // An admin's state that is older than the stored one is not
            // applied either, but it passed every check above, so it still
            // shows which admins its signer named at its epoch. A later
            // state can come from an admin that only it names, and may
            // have arrived first. The same goes below for a state of the
            // stored epoch that the stored one stands against.
            if !isCreatorsState, state.epoch < existing.epoch {
                context.groupStore.noteUnappliedState(state.asGroup, key: state.key, signedBy: state.signerFingerprint)
            }
            // Never regress the epoch: state travels over live Noise sessions,
            // so an older epoch here is a stale (or misbehaving) creator
            // device. That includes a stale removal, which must not undo a
            // later re-invite.
            guard replacesFormerAdminState || state.epoch >= existing.epoch,
                  state.epoch <= BitchatGroup.maxEpoch,
                  replacesFormerAdminState || state.epoch - existing.epoch <= BitchatGroup.maxEpochStep else {
                SecureLogger.warning("Dropping out-of-range group state (epoch \(state.epoch), current \(existing.epoch))", category: .security)
                return
            }
            // Concurrent co-admin rotations at the same epoch generate distinct
            // keys. Break equal-epoch ties deterministically by lexicographically
            // smaller key so every admin and member converges to the exact same
            // key and roster regardless of message arrival order.
            if state.epoch == existing.epoch,
               !replacesFormerAdminState,
               !isRemovalNotice,
               let existingKey = context.groupStore.key(forGroupID: existing.groupID),
               state.key != existingKey,
               !state.key.lexicographicallyPrecedes(existingKey) {
                if !isCreatorsState {
                    context.groupStore.noteUnappliedState(state.asGroup, key: state.key, signedBy: state.signerFingerprint)
                }
                SecureLogger.info(
                    "Dropping losing concurrent group rotation at epoch \(state.epoch) (deterministic tie-breaker)",
                    category: .security
                )
                return
            }
            // A state can also have the stored epoch and key and still name
            // other admins or other members. The app makes a new key for
            // every such change, so only a changed app sends this, but
            // then the two are different states, and which one stands
            // must not depend on which arrived first. The creator's state
            // stands. Otherwise the one that no longer names the other's
            // signer as an admin stands: had it arrived first, that
            // signer's state would have been refused. When each names the
            // other's signer, a fixed order of what they say decides, as the
            // order of the keys does above. Messages sealed under the state
            // that gives way stay valid, because epoch and key are the same.
            if state.epoch == existing.epoch,
               !replacesFormerAdminState,
               !isCreatorsState,
               state.key == context.groupStore.key(forGroupID: existing.groupID) {
                let incoming = state.asGroup
                let said = rolesAndMembers(of: incoming)
                let stored = rolesAndMembers(of: existing)
                saysWhatTheStoredStateSays = said == stored
                if !saysWhatTheStoredStateSays {
                    // No step at the stored epoch: the creator signed the
                    // stored state, or it was stored before signers were
                    // kept. A step without a signer is this device's own.
                    let storedStep = context.groupStore.stateLineage(forGroupID: existing.groupID)?.steps.last
                    let creatorSignedStoredState = storedStep
                        .map { $0.signer == nil && myFingerprint == existing.creatorFingerprint } ?? true
                    // Several admins can have signed the stored state. Each
                    // of them can have been the first this device heard, so
                    // one that the incoming state names is enough.
                    let storedSigners = storedStep.map(\.signers) ?? []
                    let namesStoredSigner = GroupStore.StateLineage.adminIDs(namedBy: incoming)
                        .contains { storedSigners.isEmpty ? $0 == myAdminID : storedSigners.contains($0) }
                    guard !creatorSignedStoredState,
                          !namesStoredSigner || said.lexicographicallyPrecedes(stored) else {
                        context.groupStore.noteUnappliedState(incoming, key: state.key, signedBy: state.signerFingerprint)
                        SecureLogger.info(
                            "Dropping group state that names other admins or members at the stored epoch \(state.epoch) and key: the stored state stands",
                            category: .security
                        )
                        return
                    }
                }
            }
        } else if state.key == GroupStatePayload.removalNoticeKey {
            SecureLogger.warning(
                "Dropping removal-notice group state for unknown group \(state.groupID.hexEncodedString().prefix(8))…",
                category: .security
            )
            return
        }

        // A creator-signed roster that no longer includes us is a removal.
        guard let myMemberEntry = state.members.first(where: { $0.fingerprint == myFingerprint }) else {
            if let existing {
                teardownLocalGroupState(existing, throughRemovalEpoch: state.epoch, namingAdmins: state.adminFingerprints)
                context.addSystemMessage(String(
                    format: String(localized: "system.group.removed_from", comment: "System message when removed from a group; placeholder is the group name"),
                    locale: .current,
                    existing.name
                ))
            }
            return
        }
        guard myMemberEntry.signingKey == context.mySigningPublicKey() else {
            SecureLogger.warning(
                "Dropping group state for \(state.groupID.hexEncodedString().prefix(8))…: local member signing key mismatch",
                category: .security
            )
            return
        }

        let isNewMembership = existing == nil
        let storedKey = context.groupStore.key(forGroupID: state.groupID)
        let replacedConcurrentKey = (replacesFormerAdminState || existing?.epoch == state.epoch)
            && storedKey.map { $0 != state.key } == true
        // An admin sends the stored state again on every new session, and
        // who made the state does not show. So a repeat adds its signer to
        // the record of the stored state, unless the creator signs it: then
        // it is the creator's state. A state that names other admins or
        // members at that epoch and key is not a repeat: it replaces the
        // stored one.
        let repeatsStoredState = existing?.epoch == state.epoch && storedKey == state.key && saysWhatTheStoredStateSays
        var sanitizedGroup = state.asGroup
        sanitizedGroup.name = trimmedName
        sanitizedGroup.members = enrichedRoutingMembers(
            sanitizedGroup.members,
            preserving: existing?.members ?? [],
            forGroupID: state.groupID
        )
        let isUnsolicitedInvite = isNewMembership && senderFingerprint != myFingerprint
        guard context.groupStore.upsert(
            sanitizedGroup,
            key: state.key,
            signedByCreator: state.signerFingerprint == state.creatorFingerprint,
            isUnsolicitedInvite: isUnsolicitedInvite,
            inviterFingerprint: senderFingerprint
        ) else {
            SecureLogger.error("Failed to store group state for \(trimmedName)", category: .session)
            return
        }
        if !repeatsStoredState || state.signerFingerprint == state.creatorFingerprint {
            context.groupStore.noteAppliedState(
                of: sanitizedGroup,
                key: state.key,
                signedBy: state.signerFingerprint,
                replacing: existing
            )
        } else {
            context.groupStore.noteUnappliedState(state.asGroup, key: state.key, signedBy: state.signerFingerprint)
        }
        if replacesFormerAdminState, let existing {
            SecureLogger.warning(
                "Group '\(trimmedName)' returned to the creator's state at epoch \(state.epoch): the state at epoch \(existing.epoch) came from an admin the creator no longer names",
                category: .security
            )
        }

        if replacedConcurrentKey {
            messages.discardSupersededMessages(forGroupID: state.groupID)
        }

        // Key deliveries owed for the replaced state are for a key that the
        // group no longer uses.
        if replacesFormerAdminState || !sanitizedGroup.isAdmin(fingerprint: myFingerprint) {
            context.groupStore.clearAllPendingKeyDeliveries(forGroupID: state.groupID)
        } else {
            keyDelivery.clearPendingKeyDelivery(groupID: state.groupID, fingerprint: senderFingerprint)
        }
        // Allow new key-sync requests only when this state changed the key. A
        // state that changes nothing, such as an admin's answer to our own
        // request, keeps the cooldown. Otherwise repeated envelopes with a
        // higher epoch restart the requests on every answer.
        let changedKey = isNewMembership
            || replacedConcurrentKey
            || state.epoch > (existing?.epoch ?? 0)
        if changedKey {
            inbox.resetKeySyncCooldown(forGroupID: state.groupID)
        }

        if isNewMembership {
            let inviter = state.members.first { $0.fingerprint == state.creatorFingerprint }?.nickname
                ?? context.peerNickname(for: peerID)
                ?? "?"
            let notice = String(
                format: String(localized: "system.group.joined", comment: "System message when added to a group; placeholders are the group name and the inviter"),
                locale: .current,
                trimmedName,
                inviter
            )
            context.addSystemMessage(notice)
            context.markPrivateChatUnread(sanitizedGroup.peerID)
            context.notifyGroupInvite(
                from: inviter,
                groupName: trimmedName,
                notice: notice,
                groupPeerID: sanitizedGroup.peerID
            )
        } else if isInvite == false, let existing, state.epoch > existing.epoch {
            SecureLogger.info("Group '\(trimmedName)' rotated to epoch \(state.epoch)", category: .session)
        }

        inbox.drainMessagesAwaitingMembership()
        inbox.drainBufferedGroupMessages(forGroupID: state.groupID)
    }
}
