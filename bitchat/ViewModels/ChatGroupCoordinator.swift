import BitFoundation
import BitLogger
import Foundation

@MainActor
protocol ChatGroupNoiseSessionProviding: AnyObject {
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool
    func triggerHandshake(with peerID: PeerID)
}

extension ChatViewModel: ChatGroupNoiseSessionProviding {}

/// Owns the private-groups feature: creating groups, creator-managed invites
/// and key rotation over Noise/Nostr, sealing/opening group message broadcasts,
/// and durable Nostr outbox delivery with automatic Nostr routing discovery.
@MainActor
final class ChatGroupCoordinator {
    nonisolated static let bufferedMessageTTLSeconds: TimeInterval = 60
    nonisolated static let maxBufferedMessagesPerGroup = 32
    nonisolated static let maxBufferedPayloadBytes = 65_536
    nonisolated static let keySyncRequestCooldownSeconds: TimeInterval = 10

    private struct BufferedGroupMessage {
        let payload: Data
        let messageTimestamp: Date
        let receivedAt: Date
        let observedEpoch: UInt32
    }

    private struct GroupRecipient: Hashable {
        let groupID: Data
        let fingerprint: String
    }

    private struct GroupKeyVersion: Equatable {
        let epoch: UInt32
        let key: Data
        let kind: GroupStore.PendingKeyDelivery.Kind
        let destination: String
    }

    private struct KeyRetry {
        let version: GroupKeyVersion
        let attempts: Int
        /// An exhausted delivery waits for a fresh relay connection or key version.
        let nextAttempt: Date?
    }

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

    private unowned let context: any ChatGroupContext
    private let now: () -> Date
    private var inFlightDeliveries: Set<String> = []
    private var inFlightKeyVersions: [GroupRecipient: GroupKeyVersion] = [:]
    private var keyRetries: [GroupRecipient: KeyRetry] = [:]
    private var relayGeneration: UInt64 = 0
    private let scheduleRetry: RetryScheduler
    private var keyRetryTask: Task<Void, Never>?
    private var keyRetryDeadline: Date?
    private var retryTask: Task<Void, Never>?
    private var wipeGeneration: UInt64 = 0
    /// Bounded 60s buffer for newer-epoch or momentarily undecryptable group
    /// messages received before the rotated `groupKeyUpdate` arrives.
    private var bufferedMessagesByGroupID: [Data: [BufferedGroupMessage]] = [:]
    // Targeted gift wraps can arrive before the invite during relay catch-up.
    // Use one bounded queue for all unknown groups. Mesh floods never enter it.
    private var messagesAwaitingInvite: [(groupID: Data, message: BufferedGroupMessage)] = []
    private var lastKeySyncRequestAt: [String: Date] = [:]
    private var isDrainingBufferedMessages = false
    /// Cached bidirectional Ed25519 + BIP-340 Schnorr proof binding our current
    /// signing key and Nostr identity, regenerated whenever either key changes.
    private var cachedSignedNostrBinding: (signingKey: Data, nostrPubkeyHex: String, binding: GroupCrypto.SignedNostrBinding)?
    /// This device's last change to each group, kept in memory only. If another
    /// admin's change at the same epoch wins over it, the change is sent again
    /// at the next epoch.
    private var ownGroupChanges: [Data: OwnGroupChange] = [:]

    init(
        context: any ChatGroupContext,
        now: @escaping () -> Date = Date.init,
        scheduleRetry: @escaping RetryScheduler = { delay, action in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                action()
            }
        }
    ) {
        self.context = context
        self.now = now
        self.scheduleRetry = scheduleRetry
    }

    deinit {
        retryTask?.cancel()
        keyRetryTask?.cancel()
    }

    func didDisconnectNostrRelay() {
        relayGeneration &+= 1
        inFlightKeyVersions.removeAll()
        keyRetries.removeAll()
        keyRetryTask?.cancel()
        keyRetryTask = nil
        keyRetryDeadline = nil
    }

    func resetForPanic() {
        wipeGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
        inFlightDeliveries.removeAll()
        didDisconnectNostrRelay()
        bufferedMessagesByGroupID.removeAll()
        messagesAwaitingInvite.removeAll()
        lastKeySyncRequestAt.removeAll()
        isDrainingBufferedMessages = false
        cachedSignedNostrBinding = nil
        ownGroupChanges.removeAll()
        context.groupOutboxStore?.wipe()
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
        guard let group = selectedGroup() else {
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
            meshPeerResolver: { _ in self.context.isPeerConnected(peerID) ? peerID : nil }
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
        guard let group = selectedGroup() else {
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

    // MARK: - Sending

    /// Floods the mesh and queues a Nostr copy for every other member. The
    /// local echo is `.sent` when a member is on mesh (or nobody else is in
    /// the group), else `.sending` until the first relay `OK`. Group messages
    /// have no per-member acknowledgments in v1.
    func sendGroupMessage(_ content: String, to groupPeerID: PeerID) {
        guard !content.isEmpty, content.count <= TransportConfig.maxMessageLength else { return }
        guard let group = context.groupStore.group(for: groupPeerID),
              let key = context.groupStore.key(forGroupID: group.groupID) else {
            // The person is inside the group thread; the error belongs there,
            // not on the active public timeline.
            context.addLocalPrivateSystemMessage(
                String(localized: "system.group.unknown", comment: "System message when sending into an unknown group"),
                to: groupPeerID
            )
            return
        }

        let messageID = UUID().uuidString
        let timestamp = Date()
        let payload: Data
        do {
            payload = try GroupCrypto.sealMessage(
                content: content,
                messageID: messageID,
                senderNickname: context.nickname,
                senderSigningKey: context.mySigningPublicKey(),
                senderNostrBinding: currentSignedNostrBinding(),
                timestampMs: UInt64(timestamp.timeIntervalSince1970 * 1000),
                groupID: group.groupID,
                epoch: group.epoch,
                key: key,
                sign: { [weak context] data in context?.signWithNoiseKey(data) }
            )
        } catch {
            SecureLogger.error("Failed to seal group message: \(error)", category: .encryption)
            context.addLocalPrivateSystemMessage(
                String(localized: "system.group.send_failed", comment: "System message when sealing a group message fails"),
                to: groupPeerID
            )
            return
        }

        let myFingerprint = context.myNoiseFingerprint()
        let otherMembers = group.members.filter { $0.fingerprint != myFingerprint }
        let anyMeshConnected = otherMembers.contains { context.connectedPeerID(forFingerprint: $0.fingerprint) != nil }
        let hasDurableOutbox = context.groupOutboxStore != nil
        // When nobody is on BLE mesh right now, start in `.sending`: the
        // message waits in the outbox until a DM relay confirms NIP-01 `OK`,
        // which may first need a member's Nostr pubkey to be learned. An
        // unconfirmed entry is marked `.failed` when it expires, so it must
        // not start as `.sent`, which group chats hide. Same rule as
        // `sendCrewCheckIn`.
        let initialStatus: DeliveryStatus = (hasDurableOutbox && !anyMeshConnected && !otherMembers.isEmpty) ? .sending : .sent

        let message = BitchatMessage(
            id: messageID,
            sender: context.nickname,
            content: content,
            timestamp: timestamp,
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: group.name,
            senderPeerID: context.myPeerID,
            mentions: nil,
            deliveryStatus: initialStatus
        )
        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        context.appendPrivateMessage(message, to: groupPeerID)
        context.broadcastGroupMessagePayload(payload)

        // Hybrid delivery: enqueue for every other member in the durable Nostr
        // outbox (confirmed via NIP-01 OK, flushed immediately when online and
        // retried automatically on relay reconnect or when a member's Nostr
        // pubkey is learned). Fall back to direct send when no outbox store is
        // wired (e.g. lightweight unit tests).
        if let outboxStore = context.groupOutboxStore {
            let pendingFingerprints = Set(otherMembers.map(\.fingerprint))
            if !pendingFingerprints.isEmpty {
                let evicted = outboxStore.enqueue(GroupOutboxStore.Entry(
                    groupID: group.groupID,
                    messageID: messageID,
                    payload: payload,
                    pendingMemberFingerprints: pendingFingerprints,
                    hadMeshDeliveryAtSend: anyMeshConnected,
                    createdAt: timestamp
                ))
                for dropped in evicted where !dropped.hadMeshDelivery && !dropped.hadAnyNostrConfirmation {
                    markGroupMessageFailed(dropped.messageID)
                }
                flushPendingNostrDeliveries(now: timestamp)
            }
        } else {
            for member in otherMembers {
                if let nostrPeerID = context.nostrReachablePeerID(forFingerprint: member.fingerprint) {
                    context.sendGroupMessageViaNostr(payload, to: nostrPeerID)
                } else if let pubkeyHex = resolvedNostrPubkeyHex(for: member) {
                    context.sendGroupMessageViaNostr(payload, toPubkeyHex: pubkeyHex)
                }
            }
        }
    }

    /// Re-offer locally queued messages when a group member comes back into
    /// range. Gossip can also backfill them using the same signed message ID.
    func flushPendingMeshDeliveries(now: Date = Date()) {
        guard let outbox = context.groupOutboxStore, !outbox.entries.isEmpty else { return }
        var connectedMembersByGroup: [Data: Set<String>] = [:]
        var sentIDsByGroup: [Data: Set<String>] = [:]
        for entry in outbox.entries where !entry.hadMeshDelivery {
            guard now.timeIntervalSince(entry.createdAt) <= GroupOutboxStore.messageTTLSeconds,
                  let group = context.groupStore.group(withID: entry.groupID) else { continue }
            if connectedMembersByGroup[group.groupID] == nil {
                connectedMembersByGroup[group.groupID] = Set(group.members.compactMap { member in
                    context.connectedPeerID(forFingerprint: member.fingerprint) == nil ? nil : member.fingerprint
                })
            }
            guard let connected = connectedMembersByGroup[group.groupID],
                  !entry.pendingMemberFingerprints.isDisjoint(with: connected),
                  entry.epoch == group.epoch else { continue }
            context.broadcastGroupMessagePayload(entry.payload)
            sentIDsByGroup[group.groupID, default: []].insert(entry.messageID)
            if !entry.hadAnyNostrConfirmation {
                context.setPrivateMessageDeliveryStatus(.sent, forMessageID: entry.messageID)
            }
        }
        outbox.markMeshDeliveries(sentIDsByGroup)
    }

    /// Flushes any queued group Nostr deliveries over currently connected DM
    /// relays. Safe to call on launch, relay reconnect, foreground resume,
    /// periodic sweep, or after learning a member's Nostr pubkey.
    func flushPendingNostrDeliveries(now: Date = Date()) {
        drainMessagesAwaitingMembership()
        if context.isNostrDMRelayConnected() {
            flushPendingNostrKeyDeliveries()
        }

        guard let outboxStore = context.groupOutboxStore, !outboxStore.entries.isEmpty else { return }

        if context.groupStore.hasCompleteRosterState {
            let myFingerprint = context.myNoiseFingerprint()
            var validMembersByGroupID: [Data: Set<String>] = [:]
            var currentEpochs: [Data: UInt32] = [:]
            for group in context.groupStore.groups {
                currentEpochs[group.groupID] = group.epoch
                validMembersByGroupID[group.groupID] = Set(
                    group.members.filter { $0.fingerprint != myFingerprint }.map(\.fingerprint)
                )
            }
            let expiredFailures = outboxStore.prune(
                now: now, validMembersByGroupID: validMembersByGroupID, currentEpochs: currentEpochs
            )
            for dropped in expiredFailures {
                markGroupMessageFailed(dropped.messageID)
            }
        }

        flushPendingMeshDeliveries(now: now)
        guard context.isNostrDMRelayConnected() else { return }

        let generation = wipeGeneration
        let snapshot = outboxStore.entries
        for entry in snapshot {
            guard let group = context.groupStore.group(withID: entry.groupID),
                  now.timeIntervalSince(entry.createdAt) <= GroupOutboxStore.messageTTLSeconds,
                  entry.epoch == group.epoch else { continue }
            for memberFingerprint in entry.pendingMemberFingerprints {
                guard let member = group.members.first(where: { $0.fingerprint == memberFingerprint }),
                      let pubkeyHex = resolvedNostrPubkeyHex(for: member) else {
                    continue
                }
                let deliveryKey = "\(entry.groupID.hexEncodedString()):\(entry.messageID):\(memberFingerprint)"
                guard inFlightDeliveries.insert(deliveryKey).inserted else { continue }

                context.sendGroupMessageViaNostrConfirmed(entry.payload, toPubkeyHex: pubkeyHex) { [weak self] succeeded in
                    guard let self, self.wipeGeneration == generation else { return }
                    self.inFlightDeliveries.remove(deliveryKey)
                    guard let outboxStore = self.context.groupOutboxStore,
                          let current = self.context.groupStore.group(withID: entry.groupID),
                          current.epoch == entry.epoch, current.isMember(fingerprint: memberFingerprint) else { return }
                    if succeeded {
                        let (_, shouldMarkSent) = outboxStore.markDelivered(
                            messageID: entry.messageID,
                            groupID: entry.groupID,
                            memberFingerprint: memberFingerprint
                        )
                        if shouldMarkSent {
                            self.context.setPrivateMessageDeliveryStatus(.sent, forMessageID: entry.messageID)
                        }
                    } else if self.context.isNostrDMRelayConnected() {
                        // Only burn retry budget when a DM relay was still up
                        // (e.g. relay rejected/timed out); offline drops keep
                        // the entry intact for reconnect.
                        if let dropped = outboxStore.recordRelayAttemptFailure(
                            messageID: entry.messageID,
                            groupID: entry.groupID,
                            memberFingerprint: memberFingerprint
                        ) {
                            if !dropped.hadMeshDelivery && !dropped.hadAnyNostrConfirmation {
                                self.markGroupMessageFailed(dropped.messageID)
                            }
                        } else {
                            self.scheduleOutboxRetryIfNeeded()
                        }
                    }
                }
            }
        }
    }

    private func scheduleOutboxRetryIfNeeded() {
        guard retryTask == nil else { return }
        let generation = wipeGeneration
        retryTask = scheduleRetry(15) { [weak self] in
            guard let self, self.wipeGeneration == generation else { return }
            self.retryTask = nil
            self.flushPendingNostrDeliveries()
        }
    }

    /// Refreshes all stored group rosters with any Nostr pubkeys now known via
    /// local favorites or our own Nostr identity, then flushes any queued
    /// group deliveries that just became Nostr-routable.
    func refreshMemberNostrRoutingFromFavorites() {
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
        guard case .success = createResult, let group = selectedGroup() else {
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
        guard let group = context.groupStore.group(for: groupPeerID) else {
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
            meshPeerResolver: { fingerprint in self.context.connectedPeerID(forFingerprint: fingerprint) }
        )
    }

    func removeMember(fingerprint: String, from groupPeerID: PeerID) -> CommandResult {
        guard let group = context.groupStore.group(for: groupPeerID) else {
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
        guard let group = context.groupStore.group(for: groupPeerID),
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
        ), let payload = signedStatePayload(for: rotated, key: newKey) else {
            return false
        }
        rememberOwnChange(before: group, after: rotated, key: newKey)
        distributeState(payload, group: rotated, excluding: [], type: .keyUpdate)
        return true
    }

    /// Demotes a co-admin (cannot demote the founder) and distributes an epoch rotation.
    func demoteCoAdmin(fingerprint: String, in groupPeerID: PeerID) -> Bool {
        guard let group = context.groupStore.group(for: groupPeerID),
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
        ), let payload = signedStatePayload(for: rotated, key: newKey) else {
            return false
        }
        rememberOwnChange(before: group, after: rotated, key: newKey)
        distributeState(payload, group: rotated, excluding: [], type: .keyUpdate)
        return true
    }

    /// Broadcasts a silent, sender-signed, end-to-end encrypted Crew Radar location pin
    /// over BLE mesh + Nostr to all members of `groupPeerID`.
    func sendCrewLocationBeacon(_ beacon: CrewLocationBeacon, to groupPeerID: PeerID) {
        guard !context.isStealthMode,
              let group = context.groupStore.group(for: groupPeerID),
              let key = context.groupStore.key(forGroupID: group.groupID) else {
            return
        }
        let messageID = UUID().uuidString
        let timestamp = Date()
        let timestampMs = UInt64(max(0, timestamp.timeIntervalSince1970 * 1000))
        let signingKey = context.mySigningPublicKey()
        guard signingKey.count == 32 else { return }

        guard let sealed = try? GroupCrypto.sealMessage(
            content: "",
            messageID: messageID,
            senderNickname: context.nickname,
            senderSigningKey: signingKey,
            senderNostrBinding: currentSignedNostrBinding(),
            crewLocation: beacon,
            crewCheckIn: nil,
            timestampMs: timestampMs,
            groupID: group.groupID,
            epoch: group.epoch,
            key: key,
            sign: { [weak context] data in context?.signWithNoiseKey(data) }
        ) else {
            return
        }

        let myFingerprint = context.myNoiseFingerprint()

        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        CrewRadarStore.shared.recordTelemetry(
            groupID: group.groupID,
            memberFingerprint: myFingerprint,
            nickname: context.nickname,
            location: beacon,
            checkIn: nil,
            timestamp: timestamp
        )
        context.broadcastGroupMessagePayload(sealed)
        // Privacy invariant: exact GPS coordinates are RAM-only and must never
        // be persisted in `GroupOutboxStore` on disk or retried hours past TTL.
        sendDirectNostrFanout(sealed: sealed, group: group)
    }

    /// Broadcasts a structured Crew Check-In (e.g. Safe / Moving / Meetup / SOS)
    /// with optional encrypted GPS pin over BLE mesh + Nostr.
    func sendCrewCheckIn(
        _ status: CrewCheckInStatus,
        location: CrewLocationBeacon? = nil,
        to groupPeerID: PeerID
    ) {
        guard let group = context.groupStore.group(for: groupPeerID),
              let key = context.groupStore.key(forGroupID: group.groupID) else {
            return
        }
        let messageID = UUID().uuidString
        let timestamp = Date()
        let timestampMs = UInt64(max(0, timestamp.timeIntervalSince1970 * 1000))
        let signingKey = context.mySigningPublicKey()
        guard signingKey.count == 32 else { return }

        let safeLocation = context.isStealthMode ? nil : location
        let checkIn = CrewCheckInPayload(status: status, batteryPercent: safeLocation?.batteryPercent)
        var text = status.fallbackText
        if let battery = checkIn.batteryPercent {
            text += " · \(battery)%"
        }

        guard let sealed = try? GroupCrypto.sealMessage(
            content: text,
            messageID: messageID,
            senderNickname: context.nickname,
            senderSigningKey: signingKey,
            senderNostrBinding: currentSignedNostrBinding(),
            crewLocation: safeLocation,
            crewCheckIn: checkIn,
            timestampMs: timestampMs,
            groupID: group.groupID,
            epoch: group.epoch,
            key: key,
            sign: { [weak context] data in context?.signWithNoiseKey(data) }
        ) else {
            return
        }

        let myFingerprint = context.myNoiseFingerprint()
        let otherMembers = group.members.filter { $0.fingerprint != myFingerprint }
        let anyMeshConnected = otherMembers.contains { context.connectedPeerID(forFingerprint: $0.fingerprint) != nil }
        let nostrTargetPubkeys = otherMembers.compactMap { resolvedNostrPubkeyHex(for: $0) }
        let anyNostrRoute = !nostrTargetPubkeys.isEmpty
        let hasDurableOutbox = safeLocation == nil && context.groupOutboxStore != nil
        let canAttemptConfirmedDirectNostr = safeLocation != nil && anyNostrRoute && context.isNostrDMRelayConnected()
        let initialStatus: DeliveryStatus
        if otherMembers.isEmpty || anyMeshConnected {
            initialStatus = .sent
        } else if hasDurableOutbox || canAttemptConfirmedDirectNostr || (safeLocation == nil && anyNostrRoute) {
            initialStatus = .sending
        } else {
            initialStatus = .failed(
                reason: String(
                    localized: "content.delivery.reason.not_delivered",
                    comment: "Failure reason shown when the router gave up delivering a message"
                )
            )
        }

        CrewRadarStore.shared.recordTelemetry(
            groupID: group.groupID,
            memberFingerprint: myFingerprint,
            nickname: context.nickname,
            location: safeLocation,
            checkIn: checkIn,
            timestamp: timestamp
        )

        let localMessage = BitchatMessage(
            id: messageID,
            sender: context.nickname,
            content: text,
            timestamp: timestamp,
            isRelay: false,
            isPrivate: true,
            recipientNickname: group.name,
            senderPeerID: context.myPeerID,
            deliveryStatus: initialStatus
        )
        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        _ = context.appendPrivateMessage(localMessage, to: groupPeerID)
        context.broadcastGroupMessagePayload(sealed)
        if safeLocation != nil {
            // Privacy invariant: check-ins carrying exact GPS coordinates are
            // sent immediately in RAM only (never written to disk outbox) and
            // update delivery status only after real relay confirmation/failure.
            if canAttemptConfirmedDirectNostr {
                sendConfirmedDirectNostrFanout(
                    sealed: sealed,
                    messageID: messageID,
                    recipientPubkeys: nostrTargetPubkeys,
                    hadMeshDelivery: anyMeshConnected
                )
            }
        } else {
            enqueueNostrFanout(
                sealed: sealed,
                messageID: messageID,
                group: group,
                hadMeshDelivery: anyMeshConnected,
                timestamp: timestamp
            )
        }
    }

    private func sendDirectNostrFanout(sealed: Data, group: BitchatGroup) {
        guard context.isNostrDMRelayConnected() else { return }
        let myFP = context.myNoiseFingerprint()
        let otherMembers = group.members.filter { $0.fingerprint != myFP }
        for member in otherMembers {
            if let pubkeyHex = resolvedNostrPubkeyHex(for: member) {
                context.sendGroupMessageViaNostrConfirmed(sealed, toPubkeyHex: pubkeyHex) { _ in }
            }
        }
    }

    private func sendConfirmedDirectNostrFanout(
        sealed: Data,
        messageID: String,
        recipientPubkeys: [String],
        hadMeshDelivery: Bool
    ) {
        guard !recipientPubkeys.isEmpty else { return }
        let gen = wipeGeneration
        var remaining = recipientPubkeys.count
        var anyConfirmed = false
        for pubkeyHex in recipientPubkeys {
            context.sendGroupMessageViaNostrConfirmed(sealed, toPubkeyHex: pubkeyHex) { [weak self] accepted in
                guard let self, self.wipeGeneration == gen else { return }
                remaining -= 1
                if accepted {
                    if !anyConfirmed {
                        anyConfirmed = true
                        if !hadMeshDelivery {
                            self.context.setPrivateMessageDeliveryStatus(.sent, forMessageID: messageID)
                        }
                    }
                } else if remaining == 0 && !anyConfirmed && !hadMeshDelivery {
                    self.markGroupMessageFailed(messageID)
                }
            }
        }
    }

    private func enqueueNostrFanout(
        sealed: Data,
        messageID: String,
        group: BitchatGroup,
        hadMeshDelivery: Bool,
        timestamp: Date
    ) {
        let myFP = context.myNoiseFingerprint()
        let otherMembers = group.members.filter { $0.fingerprint != myFP }
        guard !otherMembers.isEmpty else { return }
        if let outbox = context.groupOutboxStore {
            let evicted = outbox.enqueue(GroupOutboxStore.Entry(
                groupID: group.groupID,
                messageID: messageID,
                payload: sealed,
                pendingMemberFingerprints: Set(otherMembers.map(\.fingerprint)),
                hadMeshDeliveryAtSend: hadMeshDelivery,
                createdAt: timestamp
            ))
            for dropped in evicted where !dropped.hadMeshDelivery && !dropped.hadAnyNostrConfirmation {
                markGroupMessageFailed(dropped.messageID)
            }
            flushPendingNostrDeliveries(now: timestamp)
        } else {
            for member in otherMembers {
                if let nostrPeerID = context.nostrReachablePeerID(forFingerprint: member.fingerprint) {
                    context.sendGroupMessageViaNostr(sealed, to: nostrPeerID)
                } else if let pubkeyHex = resolvedNostrPubkeyHex(for: member) {
                    context.sendGroupMessageViaNostr(sealed, toPubkeyHex: pubkeyHex)
                }
            }
        }
    }

    func leaveGroup(peerID groupPeerID: PeerID) -> CommandResult {
        guard let group = context.groupStore.group(for: groupPeerID) else {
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
        guard let identity = context.cryptoIdentity(for: peerID) else {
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
              let payload = signedStatePayload(for: updated, key: key) else {
            return .error(message: String(localized: "system.group.invite_failed", comment: "Error when building or signing a group invite fails"))
        }
        rememberOwnChange(before: group, after: updated, key: key)

        deliverState(payload, group: updated, to: newMember, meshPeerID: meshPeerID, kind: .invite)
        distributeState(payload, group: updated, excluding: [identity.fingerprint], type: .keyUpdate)
        return .success(message: String(
            format: String(localized: "system.group.invited", comment: "System message after inviting someone; placeholders are the nickname and the group name"),
            locale: .current,
            displayName,
            updated.name
        ))
    }

    private func removeResolvedMember(_ member: GroupMember, from group: BitchatGroup) -> CommandResult {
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
              let payload = signedStatePayload(for: rotated, key: newKey) else {
            return .error(message: String(localized: "system.group.rotate_failed", comment: "Error when rotating the group key fails"))
        }
        rememberOwnChange(before: group, after: rotated, key: newKey)
        distributeState(payload, group: rotated, excluding: [], type: .keyUpdate)
        notifyRemovedMember(member, rotated: rotated)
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
        clearBufferedGroupMessages(forGroupID: group.groupID)
        CrewRadarStore.shared.removeGroup(group.groupID)
        PTTSettings.clearChatAutoListenPolicies(forKeys: [group.peerID.id])
    }

    // MARK: - BLE Reconnect Key Replay & Sync

    /// True when we hold buffered newer-epoch/undecryptable group messages for a
    /// group in which `fingerprint` is an authorized admin.
    func hasBufferedGroupMessagesAwaitingAdmin(fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty else { return false }
        let currentNow = now()
        pruneExpiredBufferedMessages(at: currentNow)
        for groupID in bufferedMessagesByGroupID.keys {
            if let group = context.groupStore.group(withID: groupID),
               group.isAdmin(fingerprint: fingerprint) {
                return true
            }
        }
        return false
    }

    /// Returns any admin fingerprints for groups with buffered undecryptable
    /// messages whose 16-hex short peer ID matches `peerID`.
    func adminFingerprintsAwaitingKeySync(matchingShortPeerID peerID: PeerID) -> [String] {
        let prefix = peerID.bare.lowercased()
        guard prefix.count == 16 else { return [] }
        let currentNow = now()
        pruneExpiredBufferedMessages(at: currentNow)
        var seen = Set<String>()
        var matches: [String] = []
        let myFP = context.myNoiseFingerprint()
        for groupID in bufferedMessagesByGroupID.keys {
            guard let group = context.groupStore.group(withID: groupID) else { continue }
            for adminFP in ([group.creatorFingerprint] + group.adminFingerprints)
            where adminFP != myFP && adminFP.lowercased().hasPrefix(prefix) && seen.insert(adminFP).inserted {
                matches.append(adminFP)
            }
        }
        return matches
    }

    /// Invoked when an offline BLE peer comes back into range and completes Noise
    /// authentication: replays any durable pending `groupInvite` / `groupKeyUpdate`
    /// owed to that member, and requests key sync if that peer is an admin for a
    /// group where we hold buffered newer-epoch messages.
    func replayPendingGroupKeyUpdates(forFingerprint fingerprint: String, peerID: PeerID) {
        guard !fingerprint.isEmpty,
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

        let myFingerprint = context.myNoiseFingerprint()
        let pending = context.groupStore.pendingKeyDeliveries(forMemberFingerprint: fingerprint)
        for (groupID, delivery) in pending {
            guard let group = context.groupStore.group(withID: groupID),
                  group.isMember(fingerprint: fingerprint) else {
                clearPendingKeyDelivery(groupID: groupID, fingerprint: fingerprint)
                continue
            }
            guard group.isAdmin(fingerprint: myFingerprint),
                  let key = context.groupStore.key(forGroupID: groupID),
                  let payload = signedStatePayload(for: group, key: key) else {
                continue
            }
            switch delivery.kind {
            case .invite:
                context.sendGroupInvitePayload(payload, to: peerID)
            case .keyUpdate:
                context.sendGroupKeyUpdatePayload(payload, to: peerID)
            }
            clearPendingKeyDelivery(groupID: groupID, fingerprint: fingerprint)
        }

        // Pull side: if this authenticated peer is an admin of a group where we
        // buffered newer-epoch messages while offline, request key sync immediately.
        let currentNow = now()
        pruneExpiredBufferedMessages(at: currentNow)
        for (groupID, entries) in bufferedMessagesByGroupID where !entries.isEmpty {
            guard let group = context.groupStore.group(withID: groupID),
                  group.isAdmin(fingerprint: fingerprint),
                  fingerprint != myFingerprint else {
                continue
            }
            let maxObservedEpoch = entries.map(\.observedEpoch).max() ?? group.epoch
            sendKeySyncRequest(
                for: group,
                observedEpoch: maxObservedEpoch,
                toAdminFingerprint: fingerprint,
                meshPeerID: peerID,
                at: currentNow,
                bypassCooldown: true
            )
        }
    }

    // MARK: - Receiving

    /// Decrypt-verify path for an incoming 0x25 broadcast. Drops silently for
    /// unknown groups (non-members relay but never read), stale epochs, bad
    /// sender signatures, and senders missing from the pinned roster. Buffers
    /// newer-epoch or key-mismatched messages briefly and requests an
    /// authenticated key sync so messages decrypt once the rotated key arrives.
    /// Returns false while a later invite or key could make the ciphertext readable.
    @discardableResult
    func handleGroupMessagePayload(_ payload: Data, timestamp messageTimestamp: Date, viaNostr: Bool = false) -> Bool {
        let currentNow = now()
        pruneExpiredBufferedMessages(at: currentNow)

        guard let envelope = GroupMessageEnvelope.decode(payload) else { return true }
        guard let group = context.groupStore.group(withID: envelope.groupID) else {
            guard viaNostr,
                  payload.count <= Self.maxBufferedPayloadBytes,
                  !context.groupStore.isRemoved(groupID: envelope.groupID, throughEpoch: envelope.epoch) else {
                return true
            }
            guard !messagesAwaitingInvite.contains(where: { $0.message.payload == payload }) else { return false }
            if messagesAwaitingInvite.count >= Self.maxBufferedMessagesPerGroup {
                messagesAwaitingInvite.removeFirst()
            }
            messagesAwaitingInvite.append((envelope.groupID, BufferedGroupMessage(
                payload: payload, messageTimestamp: messageTimestamp,
                receivedAt: currentNow, observedEpoch: envelope.epoch
            )))
            return false
        }
        if envelope.epoch < group.epoch {
            SecureLogger.debug("Dropping stale group message with epoch \(envelope.epoch) (current \(group.epoch))", category: .encryption)
            return true
        }
        if envelope.epoch > group.epoch {
            if !isDrainingBufferedMessages {
                SecureLogger.info(
                    "Buffering group message for newer epoch \(envelope.epoch) (local \(group.epoch)); requesting key sync",
                    category: .encryption
                )
                bufferUndecryptableGroupMessage(
                    payload: payload,
                    messageTimestamp: messageTimestamp,
                    receivedAt: currentNow,
                    groupID: group.groupID,
                    observedEpoch: envelope.epoch
                )
                requestGroupKeySyncIfPossible(for: group, observedEpoch: envelope.epoch, at: currentNow)
            }
            return false
        }
        guard let key = context.groupStore.key(forGroupID: group.groupID) else { return false }

        let plaintext: GroupMessagePlaintext
        do {
            plaintext = try GroupCrypto.openMessage(envelope, key: key)
        } catch GroupCryptoError.decryptionFailed {
            if !isDrainingBufferedMessages {
                SecureLogger.info(
                    "Buffering undecryptable group message at epoch \(envelope.epoch); requesting key sync",
                    category: .encryption
                )
                bufferUndecryptableGroupMessage(
                    payload: payload,
                    messageTimestamp: messageTimestamp,
                    receivedAt: currentNow,
                    groupID: group.groupID,
                    observedEpoch: envelope.epoch
                )
                requestGroupKeySyncIfPossible(for: group, observedEpoch: envelope.epoch, at: currentNow)
            }
            return false
        } catch {
            SecureLogger.debug("Failed to open group message: \(error)", category: .encryption)
            return true
        }

        // Sender must be pinned in the creator-signed roster; key possession
        // alone is not authorship.
        guard let member = group.member(withSigningKey: plaintext.senderSigningKey) else {
            SecureLogger.warning("Dropping group message from non-roster sender", category: .security)
            return true
        }
        // Our own broadcast echoed back via relay or sync replay.
        guard plaintext.senderSigningKey != context.mySigningPublicKey() else { return true }
        // Honor /block inside groups too: drop display + notification for a
        // blocked member, consistent with every other inbound path.
        guard !context.isFingerprintBlocked(member.fingerprint) else {
            SecureLogger.debug("Dropping group message from blocked member", category: .security)
            return true
        }

        // Learn the sender's cryptographically bound Nostr pubkey from inside
        // the encrypted group envelope (`SignedNostrBinding`) so BLE-formed
        // groups seamlessly gain Nostr delivery and verified member provenance
        // without allowing another member or admin `TLV 0x08` assertion to hijack routes.
        if let learnedNostrHex = plaintext.senderNostrPubkeyHex {
            let claimedByAnotherKnownContact = group.members.contains { other in
                guard other.fingerprint != member.fingerprint else { return false }
                return context.nostrPubkeyHex(forFingerprint: other.fingerprint) == learnedNostrHex
            }
            if !claimedByAnotherKnownContact,
               context.groupStore.recordVerifiedMemberNostrPubkey(
                   groupID: group.groupID,
                   memberFingerprint: member.fingerprint,
                   signingKey: member.signingKey,
                   nostrPubkeyHex: learnedNostrHex
               ) {
                flushPendingNostrDeliveries()
            }
        }

        // Record sender-signed Crew Radar location beacons and check-ins.
        if plaintext.crewLocation != nil || plaintext.crewCheckIn != nil {
            let senderName = member.nickname.isEmpty ? plaintext.senderNickname : member.nickname
            let msgDate = min(Date(timeIntervalSince1970: TimeInterval(plaintext.timestampMs) / 1000), Date())
            CrewRadarStore.shared.recordTelemetry(
                groupID: group.groupID,
                memberFingerprint: member.fingerprint,
                nickname: senderName,
                location: plaintext.crewLocation,
                checkIn: plaintext.crewCheckIn,
                timestamp: msgDate
            )
            // Pure silent location beacons carry empty `content` so they update
            // the Crew Radar without cluttering the chat timeline.
            if plaintext.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }

        let groupPeerID = group.peerID
        // Trust the authenticated inner timestamp (clamped so a future-dated
        // message cannot pin itself to the bottom of the timeline).
        let messageDate = min(Date(timeIntervalSince1970: TimeInterval(plaintext.timestampMs) / 1000), Date())
        let senderName = member.nickname.isEmpty ? plaintext.senderNickname : member.nickname
        let senderPeerID = PeerID(str: String(member.fingerprint.prefix(16)))
        let message = BitchatMessage(
            id: plaintext.messageID,
            sender: senderName,
            content: plaintext.content,
            timestamp: messageDate,
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: group.name,
            senderPeerID: senderPeerID,
            mentions: nil
        )

        if context.absorbFinalizedGroupVoiceNote(message, in: groupPeerID) {
            return true
        }

        guard context.appendPrivateMessage(message, to: groupPeerID) else { return true }

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == groupPeerID
        if !isViewing {
            context.markPrivateChatUnread(groupPeerID, firstUnreadMessageID: message.id)
            let age = Date().timeIntervalSince(messageDate)
            let isWithinNotifyWindow = age <= TransportConfig.nostrDMSubscribeLookbackSeconds
            let isReactionOff = MessageInteractionCodec.isReactionToggleOff(
                content: plaintext.content,
                matchingActor: { candidate in
                    if let candidatePeer = candidate.senderPeerID {
                        return candidatePeer == senderPeerID
                    }
                    return candidate.sender == senderName
                },
                in: context.privateMessages(for: groupPeerID)
            )
            if isWithinNotifyWindow && !isReactionOff {
                let isCatchUp = age > TransportConfig.notificationCatchUpThresholdSeconds
                context.notifyGroupMessage(
                    from: senderName,
                    groupName: group.name,
                    message: plaintext.content,
                    groupPeerID: groupPeerID,
                    isCatchUp: isCatchUp
                )
            }
        }
        return true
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
        let store = context.groupStore
        guard store.hasCompleteRosterState else {
            let generation = wipeGeneration
            Task { @MainActor [weak self] in
                guard await store.waitForInboundState(), let self, self.wipeGeneration == generation else { return }
                self.handleGroupStatePayload(from: peerID, payload: payload, isInvite: isInvite)
            }
            return
        }
        if !isInvite, let syncRequest = GroupKeySyncRequestPayload.decode(payload) {
            handleGroupKeySyncRequest(syncRequest, from: peerID)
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

    func resolvedNostrPubkeyHex(for member: GroupMember) -> String? {
        if let known = context.nostrPubkeyHex(forFingerprint: member.fingerprint) {
            return known
        }
        return FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex)
    }

    func currentSignedNostrBinding() -> GroupCrypto.SignedNostrBinding? {
        guard let identity = context.currentNostrIdentity() else { return nil }
        let signingKey = context.mySigningPublicKey()
        let normalizedHex = identity.publicKeyHex.lowercased()
        if let cached = cachedSignedNostrBinding,
           cached.signingKey == signingKey,
           cached.nostrPubkeyHex == normalizedHex {
            return cached.binding
        }
        guard let binding = GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: signingKey,
            nostrIdentity: identity,
            signWithEd25519: { [weak context] data in context?.signWithNoiseKey(data) }
        ) else {
            return nil
        }
        cachedSignedNostrBinding = (signingKey, normalizedHex, binding)
        return binding
    }

    func markGroupMessageFailed(_ messageID: String) {
        context.setPrivateMessageDeliveryStatus(
            .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message")),
            forMessageID: messageID
        )
    }

    func enrichedRoutingMembers(
        _ members: [GroupMember],
        preserving existing: [GroupMember] = [],
        forGroupID groupID: Data? = nil
    ) -> [GroupMember] {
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
        guard let selected = context.selectedPrivateChatPeer, selected.isGroup else { return nil }
        return context.groupStore.group(for: selected)
    }

    func signedStatePayload(for group: BitchatGroup, key: Data) -> Data? {
        let myFingerprint = context.myNoiseFingerprint()
        let signer = group.isAdmin(fingerprint: myFingerprint) ? myFingerprint : group.creatorFingerprint
        return GroupStatePayload.makeSigned(
            group: group,
            key: key,
            signerFingerprint: signer
        ) { [weak context] data in
            context?.signWithNoiseKey(data)
        }?.encode()
    }

    func isAuthenticatedMeshSessionReady(for peerID: PeerID, expectedFingerprint: String) -> Bool {
        let isConnected = context.isPeerConnected(peerID)
            || context.connectedPeerID(forFingerprint: expectedFingerprint) == peerID
        guard isConnected else { return false }
        if let sessionProvider = context as? any ChatGroupNoiseSessionProviding {
            return sessionProvider.hasEstablishedNoiseSession(with: peerID)
                && context.meshFingerprint(for: peerID) == expectedFingerprint
        }
        if let liveFP = context.meshFingerprint(for: peerID) {
            return liveFP == expectedFingerprint
        }
        return true
    }

    func flushPendingNostrKeyDeliveries() {
        let store = context.groupStore
        let myFingerprint = context.myNoiseFingerprint()
        keyRetries = keyRetries.filter { recipient, retry in
            guard let group = store.group(withID: recipient.groupID), group.isAdmin(fingerprint: myFingerprint),
                  let pending = store.pendingKeyDelivery(groupID: recipient.groupID, memberFingerprint: recipient.fingerprint) else { return false }
            return group.epoch == retry.version.epoch && pending.kind == retry.version.kind
                && store.key(forGroupID: group.groupID) == retry.version.key
        }
        for group in store.groups where group.isAdmin(fingerprint: myFingerprint) {
            let pendingMap = context.groupStore.pendingKeyDeliveries(forGroupID: group.groupID)
            guard !pendingMap.isEmpty, let key = store.key(forGroupID: group.groupID) else { continue }
            var signedPayload: Data?
            for (memberFP, delivery) in pendingMap {
                guard let member = group.members.first(where: { $0.fingerprint == memberFP }) else {
                    clearPendingKeyDelivery(groupID: group.groupID, fingerprint: memberFP)
                    continue
                }
                let recipient = GroupRecipient(groupID: group.groupID, fingerprint: memberFP)
                guard let destination = stateDestination(for: member) else { continue }
                let version = GroupKeyVersion(epoch: group.epoch, key: key, kind: delivery.kind, destination: destination)
                guard canSendState(to: recipient, version: version) else { continue }
                if signedPayload == nil {
                    signedPayload = signedStatePayload(for: group, key: key)
                }
                guard let signedPayload else { break }
                publishState(signedPayload, to: member, recipient: recipient, version: version)
            }
        }
    }

    func distributeState(
        _ payload: Data,
        group: BitchatGroup,
        excluding excludedFingerprints: Set<String>,
        type: GroupStore.PendingKeyDelivery.Kind
    ) {
        let myFingerprint = context.myNoiseFingerprint()
        for member in group.members where member.fingerprint != myFingerprint && !excludedFingerprints.contains(member.fingerprint) {
            deliverState(
                payload, group: group, to: member,
                meshPeerID: context.connectedPeerID(forFingerprint: member.fingerprint), kind: type
            )
        }
    }

    func deliverState(
        _ payload: Data,
        group: BitchatGroup,
        to member: GroupMember,
        meshPeerID: PeerID?,
        kind: GroupStore.PendingKeyDelivery.Kind
    ) {
        let store = context.groupStore
        store.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint, kind: kind, epoch: group.epoch)
        guard let pending = store.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint) else { return }
        if let meshPeerID {
            switch pending.kind {
            case .invite: context.sendGroupInvitePayload(payload, to: meshPeerID)
            case .keyUpdate: context.sendGroupKeyUpdatePayload(payload, to: meshPeerID)
            }
            if isAuthenticatedMeshSessionReady(for: meshPeerID, expectedFingerprint: member.fingerprint) {
                clearPendingKeyDelivery(groupID: group.groupID, fingerprint: member.fingerprint)
            }
        }
        if context.isNostrDMRelayConnected(), let key = store.key(forGroupID: group.groupID),
           let destination = stateDestination(for: member) {
            let recipient = GroupRecipient(groupID: group.groupID, fingerprint: member.fingerprint)
            let version = GroupKeyVersion(epoch: group.epoch, key: key, kind: pending.kind, destination: destination)
            if canSendState(to: recipient, version: version) {
                publishState(payload, to: member, recipient: recipient, version: version)
            }
        }
    }

    func clearPendingKeyDelivery(groupID: Data, fingerprint: String) {
        keyRetries.removeValue(forKey: GroupRecipient(groupID: groupID, fingerprint: fingerprint))
        context.groupStore.clearPendingKeyDelivery(groupID: groupID, memberFingerprint: fingerprint)
    }

    func stateDestination(for member: GroupMember) -> String? {
        resolvedNostrPubkeyHex(for: member) ?? context.nostrReachablePeerID(forFingerprint: member.fingerprint)?.id
    }

    private func canSendState(to recipient: GroupRecipient, version: GroupKeyVersion) -> Bool {
        guard inFlightKeyVersions[recipient] != version else { return false }
        guard let retry = keyRetries[recipient] else { return true }
        if retry.version != version {
            keyRetries.removeValue(forKey: recipient)
            return true
        }
        guard let deadline = retry.nextAttempt else { return false }
        if deadline <= now() { return true }
        scheduleKeyRetry(at: deadline)
        return false
    }

    /// Key deliveries have independent deadlines. A new earlier deadline must
    /// wake the coordinator first, while ordinary group chat keeps its own timer.
    func scheduleKeyRetry(at deadline: Date) {
        if let keyRetryDeadline, keyRetryDeadline <= deadline { return }
        keyRetryTask?.cancel()
        keyRetryDeadline = deadline
        let generation = relayGeneration
        keyRetryTask = scheduleRetry(max(0, deadline.timeIntervalSince(now()))) { [weak self] in
            guard let self, self.relayGeneration == generation, self.keyRetryDeadline == deadline else { return }
            self.keyRetryTask = nil
            self.keyRetryDeadline = nil
            if self.context.isNostrDMRelayConnected() {
                self.flushPendingNostrKeyDeliveries()
            }
        }
    }

    private func publishState(_ payload: Data, to member: GroupMember, recipient: GroupRecipient, version: GroupKeyVersion) {
        inFlightKeyVersions[recipient] = version
        let generation = relayGeneration
        context.sendGroupStateViaNostrConfirmed(payload, kind: version.kind, to: member) { [weak self] accepted in
            guard let self, self.relayGeneration == generation, self.inFlightKeyVersions[recipient] == version else { return }
            self.inFlightKeyVersions.removeValue(forKey: recipient)
            let store = self.context.groupStore
            guard let pending = store.pendingKeyDelivery(groupID: recipient.groupID, memberFingerprint: recipient.fingerprint),
                  pending.kind == version.kind, pending.epoch <= version.epoch,
                  let current = store.group(withID: recipient.groupID), current.epoch == version.epoch,
                  let currentMember = current.members.first(where: { $0.fingerprint == recipient.fingerprint }),
                  self.stateDestination(for: currentMember) == version.destination,
                  store.key(forGroupID: recipient.groupID) == version.key else {
                self.keyRetries.removeValue(forKey: recipient)
                return
            }
            if accepted {
                self.clearPendingKeyDelivery(groupID: recipient.groupID, fingerprint: recipient.fingerprint)
            } else if self.context.isNostrDMRelayConnected() {
                let attempts = (self.keyRetries[recipient]?.attempts ?? 0) + 1
                var deadline: Date?
                if attempts < GroupOutboxStore.maxSendAttempts {
                    let delay = min(15.0 * Double(1 << min(attempts - 1, 5)), 300.0)
                    deadline = self.now().addingTimeInterval(delay)
                }
                self.keyRetries[recipient] = KeyRetry(version: version, attempts: attempts, nextAttempt: deadline)
                if let deadline { self.scheduleKeyRetry(at: deadline) }
            } else {
                self.keyRetries.removeValue(forKey: recipient)
            }
        }
    }

    func bufferUndecryptableGroupMessage(
        payload: Data,
        messageTimestamp: Date,
        receivedAt: Date,
        groupID: Data,
        observedEpoch: UInt32
    ) {
        guard payload.count <= Self.maxBufferedPayloadBytes else { return }
        var queue = bufferedMessagesByGroupID[groupID] ?? []
        guard !queue.contains(where: { $0.payload == payload }) else { return }
        if queue.count >= Self.maxBufferedMessagesPerGroup {
            queue.removeFirst(queue.count - Self.maxBufferedMessagesPerGroup + 1)
        }
        queue.append(BufferedGroupMessage(
            payload: payload,
            messageTimestamp: messageTimestamp,
            receivedAt: receivedAt,
            observedEpoch: observedEpoch
        ))
        bufferedMessagesByGroupID[groupID] = queue
    }

    func drainMessagesAwaitingMembership() {
        guard !messagesAwaitingInvite.isEmpty else { return }
        pruneExpiredBufferedMessages(at: now())
        let knownGroupIDs = Set(context.groupStore.groups.map(\.groupID))
        let ready = messagesAwaitingInvite.filter { knownGroupIDs.contains($0.groupID) }
        messagesAwaitingInvite.removeAll { knownGroupIDs.contains($0.groupID) }
        for item in ready {
            handleGroupMessagePayload(item.message.payload, timestamp: item.message.messageTimestamp)
        }
    }

    func pruneExpiredBufferedMessages(at currentNow: Date) {
        messagesAwaitingInvite.removeAll { currentNow.timeIntervalSince($0.message.receivedAt) > Self.bufferedMessageTTLSeconds }
        for groupID in Array(bufferedMessagesByGroupID.keys) {
            guard let queue = bufferedMessagesByGroupID[groupID] else { continue }
            let kept = queue.filter { currentNow.timeIntervalSince($0.receivedAt) <= Self.bufferedMessageTTLSeconds }
            if kept.isEmpty {
                bufferedMessagesByGroupID.removeValue(forKey: groupID)
            } else if kept.count != queue.count {
                bufferedMessagesByGroupID[groupID] = kept
            }
        }
    }

    func clearBufferedGroupMessages(forGroupID groupID: Data) {
        bufferedMessagesByGroupID.removeValue(forKey: groupID)
        messagesAwaitingInvite.removeAll { $0.groupID == groupID }
        let prefix = "\(groupID.hexEncodedString()):"
        for key in Array(lastKeySyncRequestAt.keys) where key.hasPrefix(prefix) {
            lastKeySyncRequestAt.removeValue(forKey: key)
        }
        keyRetries = keyRetries.filter { $0.key.groupID != groupID }
        inFlightKeyVersions = inFlightKeyVersions.filter { $0.key.groupID != groupID }
    }

    func drainBufferedGroupMessages(forGroupID groupID: Data) {
        guard !isDrainingBufferedMessages else { return }
        let currentNow = now()
        pruneExpiredBufferedMessages(at: currentNow)
        guard let queue = bufferedMessagesByGroupID[groupID],
              !queue.isEmpty,
              let group = context.groupStore.group(withID: groupID) else {
            return
        }
        var stillWaiting: [BufferedGroupMessage] = []
        var readyToOpen: [BufferedGroupMessage] = []
        for entry in queue {
            if entry.observedEpoch == group.epoch {
                readyToOpen.append(entry)
            } else if entry.observedEpoch > group.epoch {
                stillWaiting.append(entry)
            }
        }
        if stillWaiting.isEmpty {
            bufferedMessagesByGroupID.removeValue(forKey: groupID)
        } else {
            bufferedMessagesByGroupID[groupID] = stillWaiting
        }
        guard !readyToOpen.isEmpty else { return }
        isDrainingBufferedMessages = true
        defer { isDrainingBufferedMessages = false }
        for entry in readyToOpen {
            handleGroupMessagePayload(entry.payload, timestamp: entry.messageTimestamp)
        }
    }

    func requestGroupKeySyncIfPossible(for group: BitchatGroup, observedEpoch: UInt32, at currentNow: Date) {
        let myFingerprint = context.myNoiseFingerprint()
        var seenAdmins = Set<String>()
        for adminFP in ([group.creatorFingerprint] + group.adminFingerprints)
        where adminFP != myFingerprint && seenAdmins.insert(adminFP).inserted {
            let meshPeerID = context.connectedPeerID(forFingerprint: adminFP)
            sendKeySyncRequest(
                for: group,
                observedEpoch: observedEpoch,
                toAdminFingerprint: adminFP,
                meshPeerID: meshPeerID,
                at: currentNow,
                bypassCooldown: false
            )
        }
    }

    func sendKeySyncRequest(
        for group: BitchatGroup,
        observedEpoch: UInt32,
        toAdminFingerprint adminFP: String,
        meshPeerID: PeerID?,
        at currentNow: Date,
        bypassCooldown: Bool
    ) {
        let myFingerprint = context.myNoiseFingerprint()
        guard !myFingerprint.isEmpty,
              !context.isFingerprintBlocked(adminFP) else {
            return
        }
        let cooldownKey = "\(group.groupID.hexEncodedString()):\(adminFP)"
        if !bypassCooldown,
           let lastSent = lastKeySyncRequestAt[cooldownKey],
           currentNow.timeIntervalSince(lastSent) < Self.keySyncRequestCooldownSeconds {
            return
        }

        let nostrPeerID = context.nostrReachablePeerID(forFingerprint: adminFP)
        let nostrPubkeyHex = group.members.first(where: { $0.fingerprint == adminFP }).flatMap { resolvedNostrPubkeyHex(for: $0) }
        let canSendNostr = (nostrPeerID != nil || nostrPubkeyHex != nil) && context.isNostrDMRelayConnected()

        // Even if the admin's BLE peer hasn't completed Noise authentication yet,
        // `sendGroupKeyUpdatePayload` queues behind a lazy Noise handshake (or we
        // trigger the handshake explicitly via `ChatGroupNoiseSessionProviding`).
        let shortAdminPeerID = meshPeerID ?? PeerID(str: String(adminFP.prefix(16)))
        let isMeshConnected = meshPeerID != nil || context.isPeerConnected(shortAdminPeerID)
        guard isMeshConnected || canSendNostr else { return }

        let timestampMs = UInt64(max(0, currentNow.timeIntervalSince1970 * 1000))
        guard let request = GroupKeySyncRequestPayload.makeSigned(
            groupID: group.groupID,
            currentEpoch: group.epoch,
            observedEpoch: observedEpoch,
            requesterFingerprint: myFingerprint,
            timestampMs: timestampMs,
            sign: { [weak context] data in context?.signWithNoiseKey(data) }
        ), let encoded = request.encode() else {
            return
        }

        lastKeySyncRequestAt[cooldownKey] = currentNow
        if isMeshConnected {
            if let sessionProvider = context as? any ChatGroupNoiseSessionProviding,
               !sessionProvider.hasEstablishedNoiseSession(with: shortAdminPeerID) {
                sessionProvider.triggerHandshake(with: shortAdminPeerID)
            }
            context.sendGroupKeyUpdatePayload(encoded, to: shortAdminPeerID)
        }
        if canSendNostr {
            if let nostrPeerID {
                context.sendGroupKeyUpdateViaNostr(encoded, to: nostrPeerID)
            } else if let nostrPubkeyHex {
                context.sendGroupKeyUpdateViaNostr(encoded, toPubkeyHex: nostrPubkeyHex)
            }
        }
    }

    func handleGroupKeySyncRequest(_ request: GroupKeySyncRequestPayload, from peerID: PeerID) {
        guard let group = context.groupStore.group(withID: request.groupID) else { return }
        let myFingerprint = context.myNoiseFingerprint()
        guard group.isAdmin(fingerprint: myFingerprint) else { return }

        let senderFingerprint: String? = {
            if let direct = context.meshFingerprint(for: peerID) {
                return direct.lowercased()
            }
            if let senderNostrHex = context.senderNostrPubkeyHex(for: peerID)?.lowercased(),
               let matchedMember = group.members.first(where: { $0.nostrPubkeyHex?.lowercased() == senderNostrHex }) {
                return matchedMember.fingerprint.lowercased()
            }
            return nil
        }()
        guard let senderFingerprint,
              senderFingerprint == request.requesterFingerprint.lowercased(),
              let member = group.members.first(where: { $0.fingerprint.lowercased() == senderFingerprint }),
              !context.isFingerprintBlocked(member.fingerprint),
              request.verifySignature(publicKey: member.signingKey) else {
            SecureLogger.warning("Dropping unauthorized or unverified group key-sync request from \(peerID.id.prefix(8))…", category: .security)
            return
        }

        guard group.epoch >= request.currentEpoch,
              let key = context.groupStore.key(forGroupID: group.groupID),
              let payload = signedStatePayload(for: group, key: key) else {
            return
        }

        let pendingKind = context.groupStore.pendingKeyDelivery(
            groupID: group.groupID,
            memberFingerprint: member.fingerprint
        )?.kind ?? .keyUpdate

        // The sender's full Noise key may identify a Nostr DM too. Resolve
        // current connectivity separately when choosing the reply transport.
        deliverState(
            payload, group: group, to: member,
            meshPeerID: context.connectedPeerID(forFingerprint: member.fingerprint), kind: pendingKind
        )
    }

    func notifyRemovedMember(_ removed: GroupMember, rotated: BitchatGroup) {
        let throwawayKey = Data(count: BitchatGroup.keyLength)
        guard let payload = signedStatePayload(for: rotated, key: throwawayKey) else { return }
        if let peerID = context.connectedPeerID(forFingerprint: removed.fingerprint) {
            context.sendGroupKeyUpdatePayload(payload, to: peerID)
        }
        if let nostrPeerID = context.nostrReachablePeerID(forFingerprint: removed.fingerprint) {
            context.sendGroupKeyUpdateViaNostr(payload, to: nostrPeerID)
        } else if let pubkeyHex = resolvedNostrPubkeyHex(for: removed) {
            context.sendGroupKeyUpdateViaNostr(payload, toPubkeyHex: pubkeyHex)
        }
    }

    func applyGroupState(from peerID: PeerID, payload: Data, isInvite: Bool) {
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
            guard state.epoch >= existing.epoch else {
                SecureLogger.warning("Dropping stale group state (epoch \(state.epoch) < \(existing.epoch))", category: .security)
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
        guard context.groupStore.upsert(sanitizedGroup, key: state.key) else {
            SecureLogger.error("Failed to store group state for \(trimmedName)", category: .session)
            return
        }

        // Same-epoch competing rotations have the same wire epoch but different
        // keys. The losing envelopes cannot be read using the winning roster.
        if replacedConcurrentKey, let outbox = context.groupOutboxStore {
            let obsolete = outbox.entries.filter { $0.groupID == state.groupID }
            outbox.removeGroup(withID: state.groupID)
            for entry in obsolete where !entry.hadMeshDelivery && !entry.hadAnyNostrConfirmation {
                markGroupMessageFailed(entry.messageID)
            }
        }

        if !sanitizedGroup.isAdmin(fingerprint: myFingerprint) {
            context.groupStore.clearAllPendingKeyDeliveries(forGroupID: state.groupID)
        } else {
            clearPendingKeyDelivery(groupID: state.groupID, fingerprint: senderFingerprint)
        }
        let cooldownPrefix = "\(state.groupID.hexEncodedString()):"
        for key in Array(lastKeySyncRequestAt.keys) where key.hasPrefix(cooldownPrefix) {
            lastKeySyncRequestAt.removeValue(forKey: key)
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

        drainMessagesAwaitingMembership()
        drainBufferedGroupMessages(forGroupID: state.groupID)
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
        guard let change = ownGroupChanges[groupID] else { return }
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
        guard var change = ownGroupChanges[state.groupID],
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
        guard let change = ownGroupChanges[state.groupID],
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
        guard let change = ownGroupChanges[state.groupID],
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
        let (members, admins) = change.applied(to: base, takeawaysOnly: takeawaysOnly)
        guard let (rotated, key) = context.groupStore.rotateKey(
            groupID: base.groupID,
            members: enrichedRoutingMembers(members, preserving: base.members, forGroupID: base.groupID),
            adminFingerprints: admins
        ), let payload = signedStatePayload(for: rotated, key: key) else {
            SecureLogger.warning("Could not send a lost group change again at epoch \(base.epoch &+ 1)", category: .session)
            return
        }
        ownGroupChanges[base.groupID] = OwnGroupChange(
            steps: change.steps,
            epoch: rotated.epoch,
            key: key,
            resends: change.resends + 1
        )
        let added = Set(rotated.members.map(\.fingerprint)).subtracting(base.members.map(\.fingerprint))
        for member in rotated.members where added.contains(member.fingerprint) {
            deliverState(
                payload, group: rotated, to: member,
                meshPeerID: context.connectedPeerID(forFingerprint: member.fingerprint), kind: .invite
            )
        }
        distributeState(payload, group: rotated, excluding: added, type: .keyUpdate)
        for member in base.members where !rotated.isMember(fingerprint: member.fingerprint) {
            notifyRemovedMember(member, rotated: rotated)
        }
        SecureLogger.info("Sent a group change again at epoch \(rotated.epoch) after a concurrent change won", category: .session)
    }
}
