import BitFoundation
import BitLogger
import Foundation

/// Owns the private-groups feature: creating groups, creator-managed invites
/// and key rotation over Noise/Nostr, sealing/opening group message broadcasts,
/// and durable Nostr outbox delivery with automatic Nostr routing discovery.
@MainActor
final class ChatGroupCoordinator {
    private unowned let context: any ChatGroupContext
    private var inFlightDeliveries: Set<String> = []
    private var retryTask: Task<Void, Never>?
    private var wipeGeneration: UInt64 = 0
    /// Cached bidirectional Ed25519 + BIP-340 Schnorr proof binding our current
    /// signing key and Nostr identity, regenerated whenever either key changes.
    private var cachedSignedNostrBinding: (signingKey: Data, nostrPubkeyHex: String, binding: GroupCrypto.SignedNostrBinding)?

    init(context: any ChatGroupContext) {
        self.context = context
    }

    deinit {
        retryTask?.cancel()
    }

    func resetForPanic() {
        wipeGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
        inFlightDeliveries.removeAll()
        cachedSignedNostrBinding = nil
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

    /// Fire-and-flood send: local echo goes straight to `.sent` because group
    /// messages have no per-member acknowledgments in v1.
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
        let anyNostrRoute = otherMembers.contains { resolvedNostrPubkeyHex(for: $0) != nil }
        let hasDurableOutbox = context.groupOutboxStore != nil
        // When nobody is on BLE mesh right now and we have a Nostr route, start
        // in `.sending` so the user sees queued progress until a DM relay
        // confirms NIP-01 `OK` (either immediately or on reconnect).
        let initialStatus: DeliveryStatus = (hasDurableOutbox && !anyMeshConnected && anyNostrRoute) ? .sending : .sent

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
                for dropped in evicted where !dropped.hadMeshDeliveryAtSend && !dropped.hadAnyNostrConfirmation {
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

    /// Flushes any queued group Nostr deliveries over currently connected DM
    /// relays. Safe to call on launch, relay reconnect, foreground resume,
    /// periodic sweep, or after learning a member's Nostr pubkey.
    func flushPendingNostrDeliveries(now: Date = Date()) {
        guard let outboxStore = context.groupOutboxStore else { return }

        if context.groupStore.hasCompleteRosterState {
            let myFingerprint = context.myNoiseFingerprint()
            var validMembersByGroupID: [Data: Set<String>] = [:]
            for group in context.groupStore.groups {
                validMembersByGroupID[group.groupID] = Set(
                    group.members.filter { $0.fingerprint != myFingerprint }.map(\.fingerprint)
                )
            }
            let expiredFailures = outboxStore.prune(now: now, validMembersByGroupID: validMembersByGroupID)
            for dropped in expiredFailures {
                markGroupMessageFailed(dropped.messageID)
            }
        }

        guard context.isNostrDMRelayConnected() else { return }

        let generation = wipeGeneration
        let snapshot = outboxStore.entries
        for entry in snapshot {
            guard let group = context.groupStore.group(withID: entry.groupID) else { continue }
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
                    guard let outboxStore = self.context.groupOutboxStore else { return }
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
                            if !dropped.hadMeshDeliveryAtSend && !dropped.hadAnyNostrConfirmation {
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

    private func scheduleOutboxRetryIfNeeded(delaySeconds: TimeInterval = 15) {
        guard retryTask == nil,
              let outboxStore = context.groupOutboxStore,
              !outboxStore.entries.isEmpty else { return }
        let generation = wipeGeneration
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.wipeGeneration == generation else { return }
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
    func createGroup(named rawName: String, initialMemberPeerIDs: [PeerID]) -> CommandResult {
        let createResult = createGroup(named: rawName)
        guard case .success = createResult, let group = selectedGroup() else {
            return createResult
        }
        for peerID in initialMemberPeerIDs {
            _ = inviteMember(peerID: peerID, into: group.peerID)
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
            for dropped in evicted where !dropped.hadMeshDeliveryAtSend && !dropped.hadAnyNostrConfirmation {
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

        if let meshPeerID {
            context.sendGroupInvitePayload(payload, to: meshPeerID)
        }
        if let nostrPeerID {
            context.sendGroupInviteViaNostr(payload, to: nostrPeerID)
        } else if let nostrPubkeyHex {
            context.sendGroupInviteViaNostr(payload, toPubkeyHex: nostrPubkeyHex)
        }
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
        distributeState(payload, group: rotated, excluding: [], type: .keyUpdate)
        notifyRemovedMember(member, rotated: rotated)
        return .success(message: String(
            format: String(localized: "system.group.removed_member", comment: "System message after removing a member and rotating the key; placeholder is the nickname"),
            locale: .current,
            member.nickname
        ))
    }

    private func performLeaveGroup(_ group: BitchatGroup, closeChatAlways: Bool) -> CommandResult {
        // Close the chat window first so any confirmation message doesn't
        // resurrect the conversation we're about to remove.
        if closeChatAlways || context.selectedPrivateChatPeer == group.peerID {
            context.endPrivateChat()
        }
        context.removePrivateChat(group.peerID)
        context.groupOutboxStore?.removeGroup(withID: group.groupID)
        context.groupStore.removeGroup(withID: group.groupID)
        CrewRadarStore.shared.removeGroup(group.groupID)
        return .success(message: String(
            format: String(localized: "system.group.left", comment: "System message after leaving a group; placeholder is the group name"),
            locale: .current,
            group.name
        ))
    }

    // MARK: - Receiving

    /// Decrypt-verify path for an incoming 0x25 broadcast. Drops silently for
    /// unknown groups (non-members relay but never read), wrong epochs, bad
    /// sender signatures, and senders missing from the pinned roster.
    func handleGroupMessagePayload(_ payload: Data, timestamp _: Date) {
        guard let envelope = GroupMessageEnvelope.decode(payload) else { return }
        guard let group = context.groupStore.group(withID: envelope.groupID) else { return }
        guard envelope.epoch == group.epoch else {
            SecureLogger.debug("Dropping group message with epoch \(envelope.epoch) (current \(group.epoch))", category: .encryption)
            return
        }
        guard let key = context.groupStore.key(forGroupID: group.groupID) else { return }

        let plaintext: GroupMessagePlaintext
        do {
            plaintext = try GroupCrypto.openMessage(envelope, key: key)
        } catch {
            SecureLogger.debug("Failed to open group message: \(error)", category: .encryption)
            return
        }

        // Sender must be pinned in the creator-signed roster; key possession
        // alone is not authorship.
        guard let member = group.member(withSigningKey: plaintext.senderSigningKey) else {
            SecureLogger.warning("Dropping group message from non-roster sender", category: .security)
            return
        }
        // Our own broadcast echoed back via relay or sync replay.
        guard plaintext.senderSigningKey != context.mySigningPublicKey() else { return }
        // Honor /block inside groups too: drop display + notification for a
        // blocked member, consistent with every other inbound path.
        guard !context.isFingerprintBlocked(member.fingerprint) else {
            SecureLogger.debug("Dropping group message from blocked member", category: .security)
            return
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
                return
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
            return
        }

        guard context.appendPrivateMessage(message, to: groupPeerID) else { return }

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == groupPeerID
        if !isViewing {
            context.markPrivateChatUnread(groupPeerID)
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
    }

    /// Accepts creator-signed group state arriving as an invite. The Noise
    /// session peer must BE the creator, the signature must verify against
    /// the creator key pinned in the roster, and we must be in the roster.
    /// For a group we already hold, the creator must be the stored one.
    func handleGroupInvitePayload(from peerID: PeerID, payload: Data) {
        applyGroupState(from: peerID, payload: payload, isInvite: true)
    }

    /// Accepts creator-signed state updates (rotation/roster). A state from
    /// the stored creator whose roster no longer includes us means we were
    /// removed: drop the group.
    func handleGroupKeyUpdatePayload(from peerID: PeerID, payload: Data) {
        applyGroupState(from: peerID, payload: payload, isInvite: false)
    }
}

private extension ChatGroupCoordinator {
    enum StateSendType {
        case invite
        case keyUpdate
    }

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

    /// Sends the state payload to every connected mesh or Nostr-reachable roster
    /// member except us and the excluded fingerprints.
    func distributeState(_ payload: Data, group: BitchatGroup, excluding excludedFingerprints: Set<String>, type: StateSendType) {
        let myFingerprint = context.myNoiseFingerprint()
        for member in group.members {
            guard member.fingerprint != myFingerprint,
                  !excludedFingerprints.contains(member.fingerprint) else { continue }
            if let peerID = context.connectedPeerID(forFingerprint: member.fingerprint) {
                switch type {
                case .invite:
                    context.sendGroupInvitePayload(payload, to: peerID)
                case .keyUpdate:
                    context.sendGroupKeyUpdatePayload(payload, to: peerID)
                }
            }
            if let nostrPeerID = context.nostrReachablePeerID(forFingerprint: member.fingerprint) {
                switch type {
                case .invite:
                    context.sendGroupInviteViaNostr(payload, to: nostrPeerID)
                case .keyUpdate:
                    context.sendGroupKeyUpdateViaNostr(payload, to: nostrPeerID)
                }
            } else if let pubkeyHex = resolvedNostrPubkeyHex(for: member) {
                switch type {
                case .invite:
                    context.sendGroupInviteViaNostr(payload, toPubkeyHex: pubkeyHex)
                case .keyUpdate:
                    context.sendGroupKeyUpdateViaNostr(payload, toPubkeyHex: pubkeyHex)
                }
            }
        }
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
        // Resolve the authenticated sender's Noise fingerprint over BLE or Nostr.
        let senderFingerprint: String? = {
            if let direct = context.meshFingerprint(for: peerID) {
                return direct
            }
            if let existing,
               let senderNostrHex = context.senderNostrPubkeyHex(for: peerID)?.lowercased() {
                if let matchedAdmin = existing.members.first(where: {
                    existing.isAdmin(fingerprint: $0.fingerprint)
                        && $0.nostrPubkeyHex?.lowercased() == senderNostrHex
                }) {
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
                return
            }
        }

        // A creator-signed roster that no longer includes us is a removal.
        guard state.members.contains(where: { $0.fingerprint == myFingerprint }) else {
            if let existing {
                if context.selectedPrivateChatPeer == existing.peerID {
                    context.endPrivateChat()
                }
                context.removePrivateChat(existing.peerID)
                context.groupOutboxStore?.removeGroup(withID: existing.groupID)
                context.groupStore.removeGroup(withID: existing.groupID)
                CrewRadarStore.shared.removeGroup(existing.groupID)
                context.addSystemMessage(String(
                    format: String(localized: "system.group.removed_from", comment: "System message when removed from a group; placeholder is the group name"),
                    locale: .current,
                    existing.name
                ))
            }
            return
        }

        let isNewMembership = existing == nil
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
    }
}
