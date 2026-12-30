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

    /// The roster and admin changes that this device made in a row, each on
    /// top of the one before it. `epoch` and `key` belong to the latest state
    /// this device signed for them.
    private struct OwnGroupChange {
        /// One change: the group it was made on and the group it made.
        struct Step {
            let before: BitchatGroup
            let after: BitchatGroup
        }

        /// Oldest first.
        let steps: [Step]
        let epoch: UInt32
        let key: Data
        /// How many times the changes were already sent again at a newer epoch.
        let resends: Int
        /// True when another admin's state at `epoch` lost the tie-break to
        /// this change and did not take away what it takes away.
        var stateWithoutTakeawaysLost = false

        var after: BitchatGroup? { steps.last?.after }

        /// The members and admins of `base` with these changes made again. The
        /// last step that changed a member or admin decides for them. Removals
        /// and demotions are always made again. Additions and promotions are
        /// made again only from the last step, and only when `takeawaysOnly` is
        /// false: an admin who saw an earlier state of mine may have taken its
        /// additions away on purpose, and making them again would give the key back.
        func applied(to base: BitchatGroup, takeawaysOnly: Bool = false) -> (members: [GroupMember], admins: [String]) {
            var memberAdded: [String: Bool] = [:]
            var adminAdded: [String: Bool] = [:]
            for step in steps {
                let beforeMembers = Set(step.before.members.map(\.fingerprint))
                let afterMembers = Set(step.after.members.map(\.fingerprint))
                beforeMembers.subtracting(afterMembers).forEach { memberAdded[$0] = false }
                afterMembers.subtracting(beforeMembers).forEach { memberAdded[$0] = true }
                let beforeAdmins = Set(step.before.adminFingerprints)
                let afterAdmins = Set(step.after.adminFingerprints)
                beforeAdmins.subtracting(afterAdmins).forEach { adminAdded[$0] = false }
                afterAdmins.subtracting(beforeAdmins).forEach { adminAdded[$0] = true }
            }
            var members = base.members.filter { memberAdded[$0.fingerprint] != false }
            var admins = base.adminFingerprints.filter { adminAdded[$0] != false }
            guard !takeawaysOnly, let last = steps.last else { return (members, admins) }
            let lastBeforeMembers = Set(last.before.members.map(\.fingerprint))
            for member in last.after.members where !lastBeforeMembers.contains(member.fingerprint)
                && !members.contains(where: { $0.fingerprint == member.fingerprint }) {
                members.append(member)
            }
            let lastBeforeAdmins = Set(last.before.adminFingerprints)
            for admin in last.after.adminFingerprints where !lastBeforeAdmins.contains(admin) && !admins.contains(admin) {
                admins.append(admin)
            }
            return (members, admins)
        }

        /// True when `group` already has these changes.
        func isApplied(to group: BitchatGroup, takeawaysOnly: Bool = false) -> Bool {
            let (members, admins) = applied(to: group, takeawaysOnly: takeawaysOnly)
            let memberFingerprints = Set(members.map(\.fingerprint))
            return memberFingerprints == Set(group.members.map(\.fingerprint))
                && Set(admins.filter(memberFingerprints.contains)).union([group.creatorFingerprint])
                    == Set(group.adminFingerprints).union([group.creatorFingerprint])
        }
    }

    /// Each re-send is a new rotation sent to every member, so an admin whose
    /// keys keep winning the tie-break can trigger only this many.
    private static let maxOwnChangeResends = 3

    typealias RetryScheduler = (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never>

    private weak var context: (any ChatGroupContext)?
    private let now: () -> Date
    private let scheduleRetry: RetryScheduler
    private let keyDelivery: GroupKeyDelivery
    private let crewRadarStore: CrewRadarStore
    private var wipeGeneration: UInt64 = 0
    /// This device's last change to each group, kept in memory only. If another
    /// admin's change at the same epoch wins over it, the change is sent again
    /// at the next epoch.
    private var ownGroupChanges: [Data: OwnGroupChange] = [:]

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
        ownGroupChanges.removeAll()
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
            nostrPubkeyHex: context.myNostrPubkeyHex()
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
        ), keyDelivery.distributeRotation(for: rotated, key: newKey, change: .roles) else { return false }
        rememberOwnChange(before: group, after: rotated, key: newKey)
        return true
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
        ), keyDelivery.distributeRotation(for: rotated, key: newKey, change: .roles) else { return false }
        rememberOwnChange(before: group, after: rotated, key: newKey)
        return true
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
        rememberOwnChange(before: group, after: updated, key: key)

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
        let remaining = enrichedRoutingMembers(
            group.members.filter { $0.fingerprint != member.fingerprint },
            preserving: group.members,
            forGroupID: group.groupID
        )
        guard let (rotated, newKey) = context.groupStore.rotateKey(groupID: group.groupID, members: remaining),
              keyDelivery.distributeRotation(for: rotated, key: newKey, change: .remove(member)) else {
            return .error(message: String(localized: "system.group.rotate_failed", comment: "Error when rotating the group key fails"))
        }
        rememberOwnChange(before: group, after: rotated, key: newKey)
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
            context.groupStore.removeGroup(withID: group.groupID, throughEpoch: removalEpoch)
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
                copy.nostrPubkeyHex = context.myNostrPubkeyHex() ?? copy.nostrPubkeyHex ?? existingPubkeys[member.fingerprint]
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

    func applyGroupState(from peerID: PeerID, payload: Data, isInvite: Bool) {
        guard let context else { return }
        guard let state = GroupStatePayload.decode(payload) else {
            SecureLogger.warning("Malformed group state payload from \(peerID.id.prefix(8))…", category: .security)
            return
        }
        let existing = context.groupStore.group(withID: state.groupID)
        let senderFingerprint = authenticatedSenderFingerprint(for: peerID, amongAdminsOf: existing)

        // For an existing group, require the authenticated sender to be an admin
        // pinned in the STORED group AND match `state.signerFingerprint`.
        // For a brand-new invite, require `senderFingerprint == state.signerFingerprint`
        // (creator or co-admin listed in the signed invite).
        let authorizedAdmins: Set<String>? = existing.map { Set($0.adminFingerprints).union([$0.creatorFingerprint]) }
        guard let senderFingerprint,
              senderFingerprint == state.signerFingerprint,
              (authorizedAdmins?.contains(senderFingerprint) ?? (senderFingerprint == state.creatorFingerprint || state.adminFingerprints.contains(senderFingerprint))) else {
            SecureLogger.warning("Dropping group state from unauthorized sender \(peerID.id.prefix(8))…", category: .security)
            sendOwnChangeAgainIfDemotedAdminRaced(state, from: peerID)
            return
        }
        guard !context.isFingerprintBlocked(senderFingerprint) else {
            SecureLogger.warning("Dropping group state from blocked sender \(senderFingerprint.prefix(8))…", category: .security)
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
            // Never regress the epoch: state travels over live Noise sessions,
            // so an older epoch here is a stale (or misbehaving) creator
            // device. That includes a stale removal, which must not undo a
            // later re-invite.
            guard state.epoch >= existing.epoch,
                  state.epoch <= BitchatGroup.maxEpoch,
                  state.epoch - existing.epoch <= BitchatGroup.maxEpochStep else {
                SecureLogger.warning("Dropping out-of-range group state (epoch \(state.epoch), current \(existing.epoch))", category: .security)
                return
            }
            // Concurrent co-admin rotations at the same epoch generate distinct
            // keys. Break equal-epoch ties deterministically by lexicographically
            // smaller key so every admin and member converges to the exact same
            // key and roster regardless of message arrival order.
            if state.epoch == existing.epoch,
               let existingKey = context.groupStore.key(forGroupID: existing.groupID),
               state.key != existingKey,
               !state.key.lexicographicallyPrecedes(existingKey) {
                SecureLogger.info(
                    "Dropping losing concurrent group rotation at epoch \(state.epoch) (deterministic tie-breaker)",
                    category: .security
                )
                rememberStateThatLostToOwnChange(state)
                return
            }
        }

        // A creator-signed roster that no longer includes us is a removal.
        guard state.members.contains(where: { $0.fingerprint == myFingerprint }) else {
            if let existing {
                teardownLocalGroupState(existing, throughRemovalEpoch: state.epoch)
                context.addSystemMessage(String(
                    format: String(localized: "system.group.removed_from", comment: "System message when removed from a group; placeholder is the group name"),
                    locale: .current,
                    existing.name
                ))
            }
            return
        }

        let isNewMembership = existing == nil
        let replacedConcurrentKey = existing?.epoch == state.epoch
            && context.groupStore.key(forGroupID: state.groupID).map { $0 != state.key } == true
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
            isUnsolicitedInvite: isUnsolicitedInvite,
            inviterFingerprint: senderFingerprint
        ) else {
            SecureLogger.error("Failed to store group state for \(trimmedName)", category: .session)
            return
        }

        if replacedConcurrentKey {
            messages.discardSupersededMessages(forGroupID: state.groupID)
        }

        if !sanitizedGroup.isAdmin(fingerprint: myFingerprint) {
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
        // The two checks need different epochs of my last change, so at most one sends.
        if replacedConcurrentKey {
            sendOwnChangeAgainIfItLost(groupID: state.groupID, epoch: state.epoch)
        }
        if let existing, replacedConcurrentKey || state.epoch > existing.epoch {
            sendOwnChangeAgainIfNextStateSkippedIt(state)
        }
    }

    /// The authenticated sender's Noise fingerprint: the live mesh session's,
    /// or over Nostr, the admin of `group` whose Nostr key sent the payload.
    func authenticatedSenderFingerprint(for peerID: PeerID, amongAdminsOf group: BitchatGroup?) -> String? {
        guard let context else { return nil }
        if let direct = context.meshFingerprint(for: peerID) {
            return direct
        }
        guard let group, let senderNostrHex = context.senderNostrPubkeyHex(for: peerID)?.lowercased() else {
            return nil
        }
        return group.members.first {
            group.isAdmin(fingerprint: $0.fingerprint) && $0.nostrPubkeyHex?.lowercased() == senderNostrHex
        }?.fingerprint
    }

    func rememberOwnChange(before: BitchatGroup, after: BitchatGroup, key: Data) {
        // A change made on top of my own last changes joins them, so a re-send
        // makes them all again.
        var steps = [OwnGroupChange.Step(before: before, after: after)]
        if let last = ownGroupChanges[after.groupID], last.epoch == before.epoch, last.isApplied(to: before, takeawaysOnly: true) {
            steps = last.steps + steps
        }
        ownGroupChanges[after.groupID] = OwnGroupChange(steps: steps, epoch: after.epoch, key: key, resends: 0)
    }

    /// Another admin's state at the epoch of my last change won the tie-break,
    /// so every member that sees both states drops my change. Make the change
    /// again on top of the winning state at the next epoch, unless the winner
    /// already has it or no longer lists me as an admin. Only the first
    /// re-send makes additions again: that winner was made without seeing any
    /// state of mine, but a later one may have been made after it.
    func sendOwnChangeAgainIfItLost(groupID: Data, epoch: UInt32) {
        guard let context, let change = ownGroupChanges[groupID] else { return }
        let takeawaysOnly = change.resends > 0
        guard change.epoch == epoch,
              change.resends < Self.maxOwnChangeResends,
              let winner = context.groupStore.group(withID: groupID),
              winner.isAdmin(fingerprint: context.myNoiseFingerprint()),
              !change.isApplied(to: winner, takeawaysOnly: takeawaysOnly) else { return }
        sendOwnChangeAgain(change, onto: winner, takeawaysOnly: takeawaysOnly)
    }

    /// Another admin's state at the epoch of my last change lost the
    /// tie-break to it and does not take away what my change takes away.
    func rememberStateThatLostToOwnChange(_ state: GroupStatePayload) {
        guard let context,
              var change = ownGroupChanges[state.groupID],
              change.epoch == state.epoch,
              context.groupStore.key(forGroupID: state.groupID) == change.key,
              !change.isApplied(to: state.asGroup, takeawaysOnly: true) else { return }
        change.stateWithoutTakeawaysLost = true
        ownGroupChanges[state.groupID] = change
    }

    /// A state without my last change's takeaways lost to it, and now a state
    /// at the next epoch gives back what my change took away. Most likely its
    /// admin made it on top of a state that lost to mine, for example as a
    /// re-send of their own lost change. Members accept it over mine because
    /// its epoch is newer, so take those members and admins out again. The
    /// admin may also have put them back on purpose, so additions are never
    /// made again here: at worst a removal is repeated.
    func sendOwnChangeAgainIfNextStateSkippedIt(_ state: GroupStatePayload) {
        guard let context,
              let change = ownGroupChanges[state.groupID],
              state.epoch == change.epoch &+ 1,
              change.stateWithoutTakeawaysLost,
              change.resends < Self.maxOwnChangeResends,
              let current = context.groupStore.group(withID: state.groupID),
              current.epoch == state.epoch,
              context.groupStore.key(forGroupID: state.groupID) == state.key,
              current.isAdmin(fingerprint: context.myNoiseFingerprint()),
              !change.isApplied(to: current, takeawaysOnly: true) else { return }
        sendOwnChangeAgain(change, onto: current, takeawaysOnly: true)
    }

    /// My last change demoted or removed an admin, and a state that admin
    /// signed at the same epoch arrives. If its key sorts first, members that
    /// got it first keep it and drop mine in the tie-break, and members that
    /// got mine first reject it, so the group splits. Send my own state again
    /// at the next epoch, which every member accepts. If that admin rotates
    /// again before it gets my state, this repeats up to the re-send limit.
    /// That admin's state is never applied here, so none of its other changes
    /// spread under my signature.
    func sendOwnChangeAgainIfDemotedAdminRaced(_ state: GroupStatePayload, from peerID: PeerID) {
        let signerFingerprint = state.signerFingerprint
        guard let context,
              let change = ownGroupChanges[state.groupID],
              change.resends < Self.maxOwnChangeResends,
              state.epoch == change.epoch,
              state.key.lexicographicallyPrecedes(change.key),
              let current = context.groupStore.group(withID: state.groupID),
              current.epoch == change.epoch,
              context.groupStore.key(forGroupID: state.groupID) == change.key,
              let before = change.steps.last?.before,
              before.isAdmin(fingerprint: signerFingerprint),
              change.after?.isAdmin(fingerprint: signerFingerprint) == false,
              !context.isFingerprintBlocked(signerFingerprint),
              authenticatedSenderFingerprint(for: peerID, amongAdminsOf: before) == signerFingerprint,
              before.hasSameCreator(as: state.asGroup),
              let signer = before.members.first(where: { $0.fingerprint == signerFingerprint }),
              state.verifyAuthorizedSignature(
                  authorizedAdmins: Set(before.adminFingerprints).union([before.creatorFingerprint]),
                  pinnedSignerSigningKey: signer.signingKey
              ) else { return }
        sendOwnChangeAgain(change, onto: current)
    }

    /// Makes `change` again on top of `base` at the next epoch and sends the
    /// new state: as an invite to the members that `base` does not have, as a
    /// key update to the other members, and as a removal notice to members of
    /// `base` that it takes out.
    private func sendOwnChangeAgain(_ change: OwnGroupChange, onto base: BitchatGroup, takeawaysOnly: Bool = false) {
        guard let context else { return }
        let (members, admins) = change.applied(to: base, takeawaysOnly: takeawaysOnly)
        guard let (rotated, key) = context.groupStore.rotateKey(
            groupID: base.groupID,
            members: enrichedRoutingMembers(members, preserving: base.members, forGroupID: base.groupID),
            adminFingerprints: admins
        ) else {
            SecureLogger.warning("Could not send a lost group change again at epoch \(base.epoch &+ 1)", category: .session)
            return
        }
        guard keyDelivery.distributeRotation(for: rotated, key: key, change: .again(
            invited: rotated.members.filter { !base.isMember(fingerprint: $0.fingerprint) },
            removed: base.members.filter { !rotated.isMember(fingerprint: $0.fingerprint) }
        )) else {
            SecureLogger.warning("Could not send a lost group change again at epoch \(rotated.epoch)", category: .session)
            return
        }
        ownGroupChanges[base.groupID] = OwnGroupChange(
            steps: change.steps,
            epoch: rotated.epoch,
            key: key,
            resends: change.resends + 1
        )
        SecureLogger.info("Sent a group change again at epoch \(rotated.epoch) after a concurrent change won", category: .session)
    }
}
