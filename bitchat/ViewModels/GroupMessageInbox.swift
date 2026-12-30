import BitFoundation
import BitLogger
import Foundation

/// Opens authenticated group messages, presents them once and requests missing
/// keys. New routes are handed back to the coordinator for a full flush.
@MainActor
final class GroupMessageInbox {
    private struct SyncTarget: Hashable {
        let groupID: Data
        let adminFingerprint: String
    }

    static let keySyncRequestCooldownSeconds: TimeInterval = 10

    private weak var context: (any ChatGroupContext)?
    private let now: () -> Date
    private let crewRadarStore: CrewRadarStore
    private let onRouteLearned: @MainActor () -> Void
    private var buffer = GroupMessageBuffer()
    private var lastKeySyncRequestAt: [SyncTarget: Date] = [:]
    private var isDrainingBufferedMessages = false

    init(
        context: (any ChatGroupContext)?,
        now: @escaping () -> Date,
        crewRadarStore: CrewRadarStore = .shared,
        onRouteLearned: @escaping @MainActor () -> Void
    ) {
        self.context = context
        self.now = now
        self.crewRadarStore = crewRadarStore
        self.onRouteLearned = onRouteLearned
    }

    func resetForPanic() {
        buffer = GroupMessageBuffer()
        lastKeySyncRequestAt.removeAll()
        isDrainingBufferedMessages = false
        GroupCrypto.clearVerifiedBindingCacheForPanic()
    }

    func removeGroup(_ groupID: Data) {
        buffer.removeGroup(groupID)
        resetKeySyncCooldown(forGroupID: groupID)
    }

    func resetKeySyncCooldown(forGroupID groupID: Data) {
        lastKeySyncRequestAt = lastKeySyncRequestAt.filter { $0.key.groupID != groupID }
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
        guard let context else { return true }
        let currentNow = now()
        buffer.removeExpired(at: currentNow)

        guard let envelope = GroupMessageEnvelope.decode(payload) else { return true }
        let entry = GroupMessageBuffer.Entry(
            groupID: envelope.groupID,
            payload: payload,
            messageTimestamp: messageTimestamp,
            receivedAt: currentNow,
            observedEpoch: envelope.epoch
        )
        guard let group = context.groupStore.group(withID: envelope.groupID) else {
            // Only targeted gift wraps can arrive ahead of the invitation.
            guard viaNostr, !context.groupStore.isRemoved(groupID: envelope.groupID, throughEpoch: envelope.epoch) else {
                return true
            }
            return !buffer.waitForInvite(entry)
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
                buffer.waitForKey(entry)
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
                buffer.waitForKey(entry)
                requestGroupKeySyncIfPossible(for: group, observedEpoch: envelope.epoch, at: currentNow)
            }
            return false
        } catch {
            // The epoch key opened it, so a key holder sent it. The refusal is a
            // bad signature or a missing field, for example no signatureV2 from
            // a build up to v2.1.0. The message is consumed and not retried.
            SecureLogger.warning("Dropping group message that failed verification: \(error)", category: .security)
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
        // A private-media ID is derived by each device from the file it
        // received. A group member cannot choose one for a group message.
        guard !PrivateMediaMessageIdentity.isStableID(plaintext.messageID) else {
            SecureLogger.warning("Dropping group message with a private-media message ID", category: .security)
            return true
        }

        // Learn the sender's cryptographically bound Nostr pubkey from inside
        // the encrypted group envelope (`SignedNostrBinding`) so BLE-formed
        // groups seamlessly gain Nostr delivery and verified member provenance
        // without allowing another member or admin `TLV 0x08` assertion to hijack routes.
        if let learnedNostrHex = plaintext.senderNostrPubkeyHex,
           context.groupStore.verifiedMemberNostrPubkeyHex(inGroup: group.groupID, member: member) != learnedNostrHex {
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
                onRouteLearned()
            }
        }

        // Reject far-future authenticated timestamps rather than clamping arbitrary UInt64 values.
        let currentTime = now()
        let currentMs = UInt64(max(0, currentTime.timeIntervalSince1970 * 1000))
        if plaintext.timestampMs > currentMs,
           plaintext.timestampMs - currentMs > TransportConfig.bleMaxTimestampSkewMs {
            SecureLogger.warning("Dropping group message with excessive future timestamp skew", category: .security)
            return true
        }

        // Record sender-signed Crew Radar location beacons and check-ins.
        if plaintext.crewLocation != nil || plaintext.crewCheckIn != nil {
            let senderName = member.nickname.isEmpty ? plaintext.senderNickname : member.nickname
            let msgDate = min(Date(timeIntervalSince1970: TimeInterval(plaintext.timestampMs) / 1000), currentTime)
            crewRadarStore.recordTelemetry(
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
        let messageDate = min(Date(timeIntervalSince1970: TimeInterval(plaintext.timestampMs) / 1000), currentTime)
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
                    isCatchUp: isCatchUp,
                    breaksThroughFocus: isEmergency(plaintext.crewCheckIn, in: group) || context.isStarredMember(member)
                )
            }
        }
        return true
    }

    /// An SOS or "need help" check-in from a crew that the user chose to be in.
    /// Anyone can add the user to a group, so being a member is not enough: the
    /// user must have created the group or share their location with it. An invite
    /// can also name the user as the creator, so a group the user never acted in
    /// does not count as theirs.
    private func isEmergency(_ checkIn: CrewCheckInPayload?, in group: BitchatGroup) -> Bool {
        guard let status = checkIn?.status, status == .sos || status == .needHelp else { return false }
        if crewRadarStore.isSharingLocation(for: group.groupID) { return true }
        guard let context else { return false }
        return group.creatorFingerprint == context.myNoiseFingerprint()
            && context.groupStore.isLocallyParticipated(groupID: group.groupID)
    }

    // MARK: - Membership and key recovery

    func drainMessagesAwaitingMembership() {
        guard buffer.hasPendingInvites, let context else { return }
        buffer.removeExpired(at: now())
        let knownGroupIDs = Set(context.groupStore.groups.map(\.groupID))
        for entry in buffer.takeJoined(knownGroupIDs) {
            handleGroupMessagePayload(entry.payload, timestamp: entry.messageTimestamp)
        }
    }

    func drainBufferedGroupMessages(forGroupID groupID: Data) {
        guard !isDrainingBufferedMessages else { return }
        buffer.removeExpired(at: now())
        guard let group = context?.groupStore.group(withID: groupID) else { return }
        let readyToOpen = buffer.takeReady(for: groupID, epoch: group.epoch)
        guard !readyToOpen.isEmpty else { return }
        isDrainingBufferedMessages = true
        defer { isDrainingBufferedMessages = false }
        for entry in readyToOpen {
            handleGroupMessagePayload(entry.payload, timestamp: entry.messageTimestamp)
        }
    }

    /// True when we hold buffered newer-epoch/undecryptable group messages for a
    /// group in which `fingerprint` is an authorized admin.
    func hasBufferedGroupMessagesAwaitingAdmin(fingerprint: String) -> Bool {
        guard let context, !fingerprint.isEmpty else { return false }
        let currentNow = now()
        buffer.removeExpired(at: currentNow)
        for groupID in buffer.groupsAwaitingKeys {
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
        guard let context, prefix.count == 16 else { return [] }
        let currentNow = now()
        buffer.removeExpired(at: currentNow)
        var seen = Set<String>()
        var matches: [String] = []
        let myFP = context.myNoiseFingerprint()
        for groupID in buffer.groupsAwaitingKeys {
            guard let group = context.groupStore.group(withID: groupID) else { continue }
            for adminFP in ([group.creatorFingerprint] + group.adminFingerprints)
            where adminFP != myFP && adminFP.lowercased().hasPrefix(prefix) && seen.insert(adminFP).inserted {
                matches.append(adminFP)
            }
        }
        return matches
    }

    func requestMissingKeys(from fingerprint: String, peerID: PeerID) {
        guard let context else { return }
        let myFingerprint = context.myNoiseFingerprint()
        // Pull side: if this authenticated peer is an admin of a group where we
        // buffered newer-epoch messages while offline, request key sync immediately.
        let currentNow = now()
        buffer.removeExpired(at: currentNow)
        for groupID in buffer.groupsAwaitingKeys {
            guard let group = context.groupStore.group(withID: groupID),
                  group.isAdmin(fingerprint: fingerprint),
                  fingerprint != myFingerprint else {
                continue
            }
            let maxObservedEpoch = buffer.newestEpoch(for: groupID) ?? group.epoch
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
}

private extension GroupMessageInbox {
    func requestGroupKeySyncIfPossible(for group: BitchatGroup, observedEpoch: UInt32, at currentNow: Date) {
        guard let context else { return }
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
        guard let context else { return }
        let myFingerprint = context.myNoiseFingerprint()
        let target = SyncTarget(groupID: group.groupID, adminFingerprint: adminFP)
        guard !myFingerprint.isEmpty,
              !context.isFingerprintBlocked(target.adminFingerprint) else {
            return
        }
        if !bypassCooldown,
           let lastSent = lastKeySyncRequestAt[target],
           currentNow.timeIntervalSince(lastSent) < Self.keySyncRequestCooldownSeconds {
            return
        }

        let nostrPeerID = context.nostrReachablePeerID(forFingerprint: target.adminFingerprint)
        let nostrPubkeyHex = group.members.first(where: { $0.fingerprint == target.adminFingerprint })
            .flatMap { context.resolvedNostrPubkeyHex(for: $0) }
        let canSendNostr = (nostrPeerID != nil || nostrPubkeyHex != nil) && context.isNostrDMRelayConnected()

        // Even if the admin's BLE peer hasn't completed Noise authentication yet,
        // `sendGroupKeyUpdatePayload` queues behind a lazy Noise handshake (or we
        // trigger the handshake explicitly via `ChatGroupNoiseSessionProviding`).
        let shortAdminPeerID = meshPeerID ?? PeerID(str: String(target.adminFingerprint.prefix(16)))
        let isMeshConnected = meshPeerID != nil || context.isPeerConnected(shortAdminPeerID)
        guard isMeshConnected || canSendNostr else { return }

        let timestampMs = UInt64(max(0, currentNow.timeIntervalSince1970 * 1000))
        guard let request = GroupKeySyncRequestPayload.makeSigned(
            groupID: target.groupID,
            currentEpoch: group.epoch,
            observedEpoch: observedEpoch,
            requesterFingerprint: myFingerprint,
            timestampMs: timestampMs,
            sign: { [weak context] data in context?.signWithNoiseKey(data) }
        ), let encoded = request.encode() else {
            return
        }

        lastKeySyncRequestAt[target] = currentNow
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
}
