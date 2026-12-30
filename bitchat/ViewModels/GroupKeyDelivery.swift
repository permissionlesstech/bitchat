import BitFoundation
import BitLogger
import Foundation
import Security

/// Owns outgoing roster changes and their acknowledgments. A retry applies to
/// one recipient, key, epoch, route and relay connection. Message delivery has
/// its own retry budget and survives a relay disconnect.
@MainActor
final class GroupKeyDelivery {
    enum Change {
        case roles
        case invite(GroupMember, meshPeerID: PeerID?)
        case remove(GroupMember)
        /// A lost change made again, which can add and remove several members.
        case again(invited: [GroupMember], removed: [GroupMember])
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

    private weak var context: (any ChatGroupContext)?
    private let now: () -> Date
    private var inFlightKeyVersions: [GroupRecipient: GroupKeyVersion] = [:]
    private var keyRetries: [GroupRecipient: KeyRetry] = [:]
    private var relayGeneration: UInt64 = 0
    private let scheduleRetry: ChatGroupCoordinator.RetryScheduler
    private var keyRetryTask: Task<Void, Never>?
    private var keyRetryDeadline: Date?

    init(
        context: any ChatGroupContext,
        now: @escaping () -> Date,
        scheduleRetry: @escaping ChatGroupCoordinator.RetryScheduler
    ) {
        self.context = context
        self.now = now
        self.scheduleRetry = scheduleRetry
    }

    deinit {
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

    func removeGroup(_ groupID: Data) {
        keyRetries = keyRetries.filter { $0.key.groupID != groupID }
        inFlightKeyVersions = inFlightKeyVersions.filter { $0.key.groupID != groupID }
    }

    /// Invitees need an invite before the other members receive updates.
    /// Removed members only receive a notice signed over a throwaway key.
    func distributeRotation(for group: BitchatGroup, key: Data, change: Change) -> Bool {
        guard let context, let payload = signedStatePayload(for: group, key: key) else { return false }
        let myFingerprint = context.myNoiseFingerprint()
        var invitedMembers: [(member: GroupMember, meshPeerID: PeerID?)] = []
        var removedMembers: [GroupMember] = []
        switch change {
        case .roles:
            break
        case let .invite(invitee, meshPeerID):
            invitedMembers = [(invitee, meshPeerID)]
        case let .remove(removed):
            removedMembers = [removed]
        case let .again(invited, removed):
            invitedMembers = invited.map { ($0, context.connectedPeerID(forFingerprint: $0.fingerprint)) }
            removedMembers = removed
        }
        let invitedFingerprints = Set(invitedMembers.map(\.member.fingerprint))
        let updatedMembers = group.members.filter {
            $0.fingerprint != myFingerprint && !invitedFingerprints.contains($0.fingerprint)
        }
        // Pre-record all pending key deliveries in a single batch persist instead of
        // one GroupStore seal/write per member.
        var batchEntries: [(memberFingerprint: String, kind: GroupStore.PendingKeyDelivery.Kind, epoch: UInt32)] = []
        batchEntries.reserveCapacity(group.members.count)
        for invited in invitedMembers {
            batchEntries.append((invited.member.fingerprint, .invite, group.epoch))
        }
        for member in updatedMembers {
            batchEntries.append((member.fingerprint, .keyUpdate, group.epoch))
        }
        context.groupStore.recordPendingKeyDeliveries(groupID: group.groupID, entries: batchEntries)

        var confirmedMeshFingerprints: [String] = []
        for invited in invitedMembers {
            if deliverState(
                payload,
                group: group,
                to: invited.member,
                meshPeerID: invited.meshPeerID,
                kind: .invite,
                alreadyRecordedPending: true,
                deferPendingClear: true
            ) {
                confirmedMeshFingerprints.append(invited.member.fingerprint)
            }
        }
        for member in updatedMembers {
            if deliverState(
                payload,
                group: group,
                to: member,
                meshPeerID: context.connectedPeerID(forFingerprint: member.fingerprint),
                kind: .keyUpdate,
                alreadyRecordedPending: true,
                deferPendingClear: true
            ) {
                confirmedMeshFingerprints.append(member.fingerprint)
            }
        }
        if !confirmedMeshFingerprints.isEmpty {
            for fp in confirmedMeshFingerprints {
                keyRetries.removeValue(forKey: GroupRecipient(groupID: group.groupID, fingerprint: fp))
            }
            context.groupStore.clearPendingKeyDeliveries(groupID: group.groupID, memberFingerprints: confirmedMeshFingerprints)
        }
        for removed in removedMembers {
            notifyRemovedMember(removed, rotated: group)
        }
        return true
    }

    func replayPendingUpdates(forFingerprint fingerprint: String, peerID: PeerID) {
        guard let context else { return }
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
    }

    func flushPendingNostrKeyDeliveries() {
        guard let context, context.isNostrDMRelayConnected() else { return }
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
                guard let destination = stateDestination(for: member, in: group) else { continue }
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

    func handleGroupKeySyncRequest(_ request: GroupKeySyncRequestPayload, from peerID: PeerID) {
        guard let context else { return }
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

    func clearPendingKeyDelivery(groupID: Data, fingerprint: String) {
        keyRetries.removeValue(forKey: GroupRecipient(groupID: groupID, fingerprint: fingerprint))
        context?.groupStore.clearPendingKeyDelivery(groupID: groupID, memberFingerprint: fingerprint)
    }
}

private extension GroupKeyDelivery {
    func signedStatePayload(for group: BitchatGroup, key: Data) -> Data? {
        guard let context else { return nil }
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
        guard let context else { return false }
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

    @discardableResult
    func deliverState(
        _ payload: Data,
        group: BitchatGroup,
        to member: GroupMember,
        meshPeerID: PeerID?,
        kind: GroupStore.PendingKeyDelivery.Kind,
        alreadyRecordedPending: Bool = false,
        deferPendingClear: Bool = false
    ) -> Bool {
        guard let context else { return false }
        let store = context.groupStore
        if !alreadyRecordedPending {
            store.recordPendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint, kind: kind, epoch: group.epoch)
        }
        guard let pending = store.pendingKeyDelivery(groupID: group.groupID, memberFingerprint: member.fingerprint) else { return false }
        var deliveredOverAuthenticatedMesh = false
        if let meshPeerID {
            switch pending.kind {
            case .invite: context.sendGroupInvitePayload(payload, to: meshPeerID)
            case .keyUpdate: context.sendGroupKeyUpdatePayload(payload, to: meshPeerID)
            }
            if isAuthenticatedMeshSessionReady(for: meshPeerID, expectedFingerprint: member.fingerprint) {
                deliveredOverAuthenticatedMesh = true
                if !deferPendingClear {
                    clearPendingKeyDelivery(groupID: group.groupID, fingerprint: member.fingerprint)
                }
            }
        }
        if context.isNostrDMRelayConnected(), let key = store.key(forGroupID: group.groupID),
           let destination = stateDestination(for: member, in: group) {
            let recipient = GroupRecipient(groupID: group.groupID, fingerprint: member.fingerprint)
            let version = GroupKeyVersion(epoch: group.epoch, key: key, kind: pending.kind, destination: destination)
            if canSendState(to: recipient, version: version) {
                publishState(payload, to: member, recipient: recipient, version: version)
            }
        }
        return deliveredOverAuthenticatedMesh
    }

    func stateDestination(for member: GroupMember, in group: BitchatGroup) -> String? {
        guard let context else { return nil }
        return context.keyDeliveryNostrPubkeyHex(for: member, inGroup: group.groupID)
            ?? context.nostrReachablePeerID(forFingerprint: member.fingerprint)?.id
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
            self.flushPendingNostrKeyDeliveries()
        }
    }

    private func publishState(_ payload: Data, to member: GroupMember, recipient: GroupRecipient, version: GroupKeyVersion) {
        guard let context else { return }
        inFlightKeyVersions[recipient] = version
        let generation = relayGeneration
        // The state carries the group key, so the roster's Nostr key for the
        // member is replaced with the one that is known to be theirs.
        var provenMember = member
        provenMember.nostrPubkeyHex = context.keyDeliveryNostrPubkeyHex(for: member, inGroup: recipient.groupID)
        context.sendGroupStateViaNostrConfirmed(payload, kind: version.kind, to: provenMember) { [weak self] accepted in
            guard let self, let context = self.context, self.relayGeneration == generation, self.inFlightKeyVersions[recipient] == version else { return }
            self.inFlightKeyVersions.removeValue(forKey: recipient)
            let store = context.groupStore
            guard let pending = store.pendingKeyDelivery(groupID: recipient.groupID, memberFingerprint: recipient.fingerprint),
                  pending.kind == version.kind, pending.epoch <= version.epoch,
                  let current = store.group(withID: recipient.groupID), current.epoch == version.epoch,
                  let currentMember = current.members.first(where: { $0.fingerprint == recipient.fingerprint }),
                  self.stateDestination(for: currentMember, in: current) == version.destination,
                  store.key(forGroupID: recipient.groupID) == version.key else {
                self.keyRetries.removeValue(forKey: recipient)
                return
            }
            if accepted {
                self.clearPendingKeyDelivery(groupID: recipient.groupID, fingerprint: recipient.fingerprint)
            } else if context.isNostrDMRelayConnected() {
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

    func notifyRemovedMember(_ removed: GroupMember, rotated: BitchatGroup) {
        guard let context else { return }
        var throwawayKey = Data(count: BitchatGroup.keyLength)
        let randomStatus = throwawayKey.withUnsafeMutableBytes { buf -> OSStatus in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, BitchatGroup.keyLength, base)
        }
        guard randomStatus == errSecSuccess else { return }
        guard let payload = signedStatePayload(for: rotated, key: throwawayKey) else { return }
        if let peerID = context.connectedPeerID(forFingerprint: removed.fingerprint) {
            context.sendGroupKeyUpdatePayload(payload, to: peerID)
        }
        if let nostrPeerID = context.nostrReachablePeerID(forFingerprint: removed.fingerprint) {
            context.sendGroupKeyUpdateViaNostr(payload, to: nostrPeerID)
        } else if let pubkeyHex = context.resolvedNostrPubkeyHex(for: removed) {
            context.sendGroupKeyUpdateViaNostr(payload, toPubkeyHex: pubkeyHex)
        }
    }
}
