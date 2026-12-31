import BitFoundation
import BitLogger
import Foundation

/// Seals outgoing chat and crew payloads and tracks their delivery. Text and
/// check-ins without a location share a durable queue. Precise locations
/// travel directly and never enter the queue.
@MainActor
final class GroupMessageDelivery {
    /// Gets the first status of a crew send. For a send that carries a location
    /// it also gets the relays' final answer, if the first status was `.sending`.
    typealias StatusHandler = @MainActor @Sendable (DeliveryStatus) -> Void

    private struct DeliveryID: Hashable {
        let groupID: Data
        let messageID: String
        let fingerprint: String
    }

    private weak var context: (any ChatGroupContext)?
    private let scheduleRetry: ChatGroupCoordinator.RetryScheduler
    private let crewRadarStore: CrewRadarStore
    private let requestFlush: @MainActor (Date) -> Void
    private var inFlightDeliveries: Set<DeliveryID> = []
    private var retryTask: Task<Void, Never>?
    private var wipeGeneration: UInt64 = 0
    /// Cached bidirectional Ed25519 + BIP-340 Schnorr proof binding our current
    /// signing key and Nostr identity, regenerated whenever either key changes.
    private var cachedSignedNostrBinding: (signingKey: Data, nostrPubkeyHex: String, binding: GroupCrypto.SignedNostrBinding)?

    init(
        context: (any ChatGroupContext)?,
        scheduleRetry: @escaping ChatGroupCoordinator.RetryScheduler,
        crewRadarStore: CrewRadarStore = .shared,
        requestFlush: @escaping @MainActor (Date) -> Void
    ) {
        self.context = context
        self.scheduleRetry = scheduleRetry
        self.crewRadarStore = crewRadarStore
        self.requestFlush = requestFlush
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
        context?.groupOutboxStore?.wipe()
    }

    /// The winning key can replace a local key without increasing the epoch.
    /// No pending envelope sealed with the losing key can still be opened.
    func discardSupersededMessages(forGroupID groupID: Data) {
        guard let outbox = context?.groupOutboxStore else { return }
        let obsolete = outbox.entries.filter { $0.groupID == groupID }
        outbox.removeGroup(withID: groupID)
        for entry in obsolete where !entry.hadMeshDelivery && !entry.hadAnyNostrConfirmation {
            markGroupMessageFailed(entry.messageID)
        }
    }

    // MARK: - Sending

    /// Floods the mesh and queues a Nostr copy for every other member. The
    /// local echo is `.sent` when a member is on mesh (or nobody else is in
    /// the group), else `.sending` until the first relay `OK`. Group messages
    /// have no per-member acknowledgments in v1.
    func sendGroupMessage(_ content: String, to groupPeerID: PeerID) {
        guard let context, !content.isEmpty, content.count <= TransportConfig.maxMessageLength else { return }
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

        enqueueNostrFanout(
            sealed: payload,
            messageID: messageID,
            groupID: group.groupID,
            otherMembers: otherMembers,
            hadMeshDelivery: anyMeshConnected,
            timestamp: timestamp
        )
    }

    /// Broadcasts a silent, sender-signed, end-to-end encrypted Crew Radar location pin
    /// over BLE mesh + Nostr to all members of `groupPeerID`.
    func sendCrewLocationBeacon(
        _ beacon: CrewLocationBeacon,
        to groupPeerID: PeerID,
        onStatus: @escaping StatusHandler = { _ in }
    ) {
        guard let context, !context.isStealthMode,
              let group = context.groupStore.group(for: groupPeerID),
              let key = context.groupStore.key(forGroupID: group.groupID) else {
            onStatus(Self.notDelivered)
            return
        }
        let messageID = UUID().uuidString
        let timestamp = Date()
        let timestampMs = UInt64(max(0, timestamp.timeIntervalSince1970 * 1000))
        let signingKey = context.mySigningPublicKey()

        guard signingKey.count == 32, let sealed = try? GroupCrypto.sealMessage(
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
            onStatus(Self.notDelivered)
            return
        }

        let myFingerprint = context.myNoiseFingerprint()
        let otherMembers = group.members.filter { $0.fingerprint != myFingerprint }
        let onMesh = canReachAnyOverMesh(otherMembers)
        let relayTargets = context.isNostrDMRelayConnected()
            ? otherMembers.compactMap { context.resolvedNostrPubkeyHex(for: $0) }
            : []

        context.groupStore.markLocallyParticipated(groupID: group.groupID)
        crewRadarStore.recordTelemetry(
            groupID: group.groupID,
            memberFingerprint: myFingerprint,
            nickname: context.nickname,
            location: beacon,
            checkIn: nil,
            timestamp: timestamp
        )
        context.broadcastGroupMessagePayload(sealed)
        // Same rule as a check-in with a location: nothing is queued, so a pin
        // that no member can get now has failed.
        if otherMembers.isEmpty || onMesh {
            onStatus(.sent)
        } else {
            onStatus(relayTargets.isEmpty ? Self.notDelivered : .sending)
        }
        // Privacy invariant: exact GPS coordinates are RAM-only and must never
        // be persisted in `GroupOutboxStore` on disk or retried hours past TTL.
        sendConfirmedDirectNostrFanout(
            sealed: sealed,
            recipientPubkeys: relayTargets,
            hadMeshDelivery: onMesh,
            onFinalStatus: onStatus
        )
    }

    /// Broadcasts a structured Crew Check-In (e.g. Safe / Moving / Meetup / SOS)
    /// with optional encrypted GPS pin over BLE mesh + Nostr.
    func sendCrewCheckIn(
        _ status: CrewCheckInStatus,
        location: CrewLocationBeacon? = nil,
        to groupPeerID: PeerID,
        onStatus: @escaping StatusHandler = { _ in }
    ) {
        guard let context else {
            onStatus(Self.notDelivered)
            return
        }
        guard let group = context.groupStore.group(for: groupPeerID),
              let key = context.groupStore.key(forGroupID: group.groupID) else {
            context.addLocalPrivateSystemMessage(
                String(localized: "system.group.unknown", comment: "System message when sending into an unknown group"),
                to: groupPeerID
            )
            onStatus(Self.notDelivered)
            return
        }
        let messageID = UUID().uuidString
        let timestamp = Date()
        let timestampMs = UInt64(max(0, timestamp.timeIntervalSince1970 * 1000))
        let signingKey = context.mySigningPublicKey()

        let safeLocation = context.isStealthMode ? nil : location
        let checkIn = CrewCheckInPayload(status: status, batteryPercent: safeLocation?.batteryPercent)
        var text = status.fallbackText
        if let battery = checkIn.batteryPercent {
            text += " · \(battery)%"
        }

        guard signingKey.count == 32, let sealed = try? GroupCrypto.sealMessage(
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
            context.addLocalPrivateSystemMessage(
                String(localized: "system.group.send_failed", comment: "System message when sealing a group message fails"),
                to: groupPeerID
            )
            onStatus(Self.notDelivered)
            return
        }

        let myFingerprint = context.myNoiseFingerprint()
        let otherMembers = group.members.filter { $0.fingerprint != myFingerprint }
        let anyMeshConnected = safeLocation == nil
            ? otherMembers.contains { context.connectedPeerID(forFingerprint: $0.fingerprint) != nil }
            : canReachAnyOverMesh(otherMembers)
        let nostrTargetPubkeys = otherMembers.compactMap { context.resolvedNostrPubkeyHex(for: $0) }
        let anyNostrRoute = !nostrTargetPubkeys.isEmpty
        let hasDurableOutbox = safeLocation == nil && context.groupOutboxStore != nil
        let canAttemptConfirmedDirectNostr = safeLocation != nil && anyNostrRoute && context.isNostrDMRelayConnected()
        let initialStatus: DeliveryStatus
        if otherMembers.isEmpty || anyMeshConnected {
            initialStatus = .sent
        } else if hasDurableOutbox || canAttemptConfirmedDirectNostr || (safeLocation == nil && anyNostrRoute) {
            initialStatus = .sending
        } else {
            initialStatus = Self.notDelivered
        }

        crewRadarStore.recordTelemetry(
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
        onStatus(initialStatus)
        if safeLocation != nil {
            // Privacy invariant: check-ins carrying exact GPS coordinates are
            // sent immediately in RAM only (never written to disk outbox) and
            // update delivery status only after real relay confirmation/failure.
            if canAttemptConfirmedDirectNostr {
                sendConfirmedDirectNostrFanout(
                    sealed: sealed,
                    recipientPubkeys: nostrTargetPubkeys,
                    hadMeshDelivery: anyMeshConnected
                ) { [weak context] finalStatus in
                    context?.setPrivateMessageDeliveryStatus(finalStatus, forMessageID: messageID)
                    onStatus(finalStatus)
                }
            }
        } else {
            enqueueNostrFanout(
                sealed: sealed,
                messageID: messageID,
                groupID: group.groupID,
                otherMembers: otherMembers,
                hadMeshDelivery: anyMeshConnected,
                timestamp: timestamp
            )
        }
    }

    // MARK: - Durable delivery

    /// Re-offer locally queued messages when a group member comes back into
    /// range. Gossip can also backfill them using the same signed message ID.
    func flushPendingMeshDeliveries(now: Date) {
        guard let context, let outbox = context.groupOutboxStore, !outbox.entries.isEmpty else { return }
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
    func flushPendingNostrDeliveries(now: Date) {
        guard let context, let outboxStore = context.groupOutboxStore, !outboxStore.entries.isEmpty else { return }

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
        // Resolve each (group, memberFingerprint) -> Nostr pubkey ONCE per flush
        // instead of scanning `group.members` and querying Keychain/favorites per message.
        var groupCache: [Data: BitchatGroup] = [:]
        var memberPubkeysByGroupID: [Data: [String: String?]] = [:]
        for entry in snapshot {
            let group: BitchatGroup
            if let cached = groupCache[entry.groupID] {
                group = cached
            } else if let fetched = context.groupStore.group(withID: entry.groupID) {
                groupCache[entry.groupID] = fetched
                group = fetched
            } else {
                continue
            }
            guard now.timeIntervalSince(entry.createdAt) <= GroupOutboxStore.messageTTLSeconds,
                  entry.epoch == group.epoch else { continue }
            var pubkeysByFP: [String: String?]
            if let cachedMap = memberPubkeysByGroupID[entry.groupID] {
                pubkeysByFP = cachedMap
            } else {
                var built: [String: String?] = [:]
                built.reserveCapacity(group.members.count)
                for member in group.members {
                    built[member.fingerprint] = context.resolvedNostrPubkeyHex(for: member)
                }
                memberPubkeysByGroupID[entry.groupID] = built
                pubkeysByFP = built
            }
            for memberFingerprint in entry.pendingMemberFingerprints {
                guard let resolved = pubkeysByFP[memberFingerprint],
                      let pubkeyHex = resolved else {
                    continue
                }
                let deliveryKey = DeliveryID(groupID: entry.groupID, messageID: entry.messageID, fingerprint: memberFingerprint)
                guard inFlightDeliveries.insert(deliveryKey).inserted else { continue }

                context.sendGroupMessageViaNostrConfirmed(entry.payload, toPubkeyHex: pubkeyHex) { [weak self, epoch = entry.epoch] succeeded in
                    guard let self, let context = self.context, self.wipeGeneration == generation else { return }
                    self.inFlightDeliveries.remove(deliveryKey)
                    guard let outboxStore = context.groupOutboxStore,
                          let current = context.groupStore.group(withID: deliveryKey.groupID),
                          current.epoch == epoch, current.isMember(fingerprint: deliveryKey.fingerprint) else { return }
                    if succeeded {
                        let (_, shouldMarkSent) = outboxStore.markDelivered(
                            messageID: deliveryKey.messageID,
                            groupID: deliveryKey.groupID,
                            memberFingerprint: deliveryKey.fingerprint
                        )
                        if shouldMarkSent {
                            context.setPrivateMessageDeliveryStatus(.sent, forMessageID: deliveryKey.messageID)
                        }
                    } else if context.isNostrDMRelayConnected() {
                        // Only burn retry budget when a DM relay was still up
                        // (e.g. relay rejected/timed out); offline drops keep
                        // the entry intact for reconnect.
                        if let dropped = outboxStore.recordRelayAttemptFailure(
                            messageID: deliveryKey.messageID,
                            groupID: deliveryKey.groupID,
                            memberFingerprint: deliveryKey.fingerprint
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
}

private extension GroupMessageDelivery {
    func scheduleOutboxRetryIfNeeded() {
        guard retryTask == nil else { return }
        let generation = wipeGeneration
        retryTask = scheduleRetry(15) { [weak self] in
            guard let self, self.wipeGeneration == generation, let context = self.context else { return }
            self.retryTask = nil
            withExtendedLifetime(context) { self.requestFlush(Date()) }
        }
    }

    func enqueueNostrFanout(
        sealed: Data,
        messageID: String,
        groupID: Data,
        otherMembers: [GroupMember],
        hadMeshDelivery: Bool,
        timestamp: Date
    ) {
        guard let context, !otherMembers.isEmpty else { return }
        if let outbox = context.groupOutboxStore {
            let evicted = outbox.enqueue(GroupOutboxStore.Entry(
                groupID: groupID,
                messageID: messageID,
                payload: sealed,
                pendingMemberFingerprints: Set(otherMembers.map(\.fingerprint)),
                hadMeshDeliveryAtSend: hadMeshDelivery,
                createdAt: timestamp
            ))
            for dropped in evicted where !dropped.hadMeshDelivery && !dropped.hadAnyNostrConfirmation {
                markGroupMessageFailed(dropped.messageID)
            }
            requestFlush(timestamp)
        } else {
            for member in otherMembers {
                if let nostrPeerID = context.nostrReachablePeerID(forFingerprint: member.fingerprint) {
                    context.sendGroupMessageViaNostr(sealed, to: nostrPeerID)
                } else if let pubkeyHex = context.resolvedNostrPubkeyHex(for: member) {
                    context.sendGroupMessageViaNostr(sealed, toPubkeyHex: pubkeyHex)
                }
            }
        }
    }

    // MARK: - Ephemeral delivery

    /// A send with a location goes out once and is never queued, so its status
    /// must count every way it can arrive. The broadcast floods, so that
    /// includes a member the mesh reaches only through other phones.
    func canReachAnyOverMesh(_ members: [GroupMember]) -> Bool {
        guard let context else { return false }
        return members.contains { member in
            context.connectedPeerID(forFingerprint: member.fingerprint) != nil
                || context.isPeerReachable(PeerID(str: String(member.fingerprint.prefix(16))))
        }
    }

    /// Calls `onFinalStatus` once: `.sent` when the first copy is accepted, or
    /// not delivered when every copy is refused. After a mesh delivery the
    /// message already counts as sent, so it is not called.
    func sendConfirmedDirectNostrFanout(
        sealed: Data,
        recipientPubkeys: [String],
        hadMeshDelivery: Bool,
        onFinalStatus: @escaping StatusHandler
    ) {
        guard let context, !recipientPubkeys.isEmpty else { return }
        let gen = wipeGeneration
        var remaining = recipientPubkeys.count
        var anyConfirmed = false
        for pubkeyHex in recipientPubkeys {
            context.sendGroupMessageViaNostrConfirmed(sealed, toPubkeyHex: pubkeyHex) { [weak self] accepted in
                guard let self, self.context != nil, self.wipeGeneration == gen else { return }
                remaining -= 1
                if accepted {
                    if !anyConfirmed {
                        anyConfirmed = true
                        if !hadMeshDelivery {
                            onFinalStatus(.sent)
                        }
                    }
                } else if remaining == 0 && !anyConfirmed && !hadMeshDelivery {
                    onFinalStatus(Self.notDelivered)
                }
            }
        }
    }

    func currentSignedNostrBinding() -> GroupCrypto.SignedNostrBinding? {
        guard let context, !context.isStealthMode,
              let identity = context.currentNostrIdentity() else {
            cachedSignedNostrBinding = nil
            return nil
        }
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

    static var notDelivered: DeliveryStatus {
        .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message"))
    }

    func markGroupMessageFailed(_ messageID: String) {
        context?.setPrivateMessageDeliveryStatus(Self.notDelivered, forMessageID: messageID)
    }
}
