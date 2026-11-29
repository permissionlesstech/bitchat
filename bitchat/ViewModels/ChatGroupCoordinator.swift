import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatGroupCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` exemplar: the coordinator depends on the
/// minimal context it actually uses instead of holding an `unowned` back-ref
/// to the whole `ChatViewModel`. Group chats are keyed like direct chats
/// (virtual "group_" peer IDs), so the conversation intents below reuse the
/// private-chat store operations.
@MainActor
protocol ChatGroupContext: AnyObject {
    // MARK: Identity & state
    var nickname: String { get }
    var myPeerID: PeerID { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var isAppActive: Bool { get }
    var groupStore: GroupStore { get }
    var groupOutboxStore: GroupOutboxStore? { get }

    /// Fingerprint of our own Noise static identity key.
    func myNoiseFingerprint() -> String
    /// Our Ed25519 signing public key.
    func mySigningPublicKey() -> Data
    /// Signs `data` with our Noise signing key.
    func signWithNoiseKey(_ data: Data) -> Data?

    // MARK: Peers
    func getPeerIDForNickname(_ nickname: String) -> PeerID?
    func isPeerConnected(_ peerID: PeerID) -> Bool
    func peerNickname(for peerID: PeerID) -> String?
    /// The peer's Noise fingerprint from the live session/registry.
    func meshFingerprint(for peerID: PeerID) -> String?
    /// Full 64-hex Nostr sender pubkey recorded for `peerID` (for inbound Nostr key updates).
    func senderNostrPubkeyHex(for peerID: PeerID) -> String?
    /// The peer's persisted crypto identity (fingerprint + signing key), if
    /// the identity store has a signature-verified announce for them.
    func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)?
    /// The connected short peer ID whose fingerprint matches, if any.
    func connectedPeerID(forFingerprint fingerprint: String) -> PeerID?
    /// A Nostr-reachable peer ID (full 64-hex Noise key) whose fingerprint matches, if any.
    func nostrReachablePeerID(forFingerprint fingerprint: String) -> PeerID?
    /// Our own 64-hex x-only Nostr public key, if initialized.
    func myNostrPubkeyHex() -> String?
    /// Our own Nostr identity (used to sign bidirectional group Nostr route proofs).
    func currentNostrIdentity() -> NostrIdentity?
    /// Known 64-hex x-only Nostr public key for a peer fingerprint, if any.
    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String?
    /// Whether the user has blocked the identity with this Noise fingerprint.
    func isFingerprintBlocked(_ fingerprint: String) -> Bool

    // MARK: Transport
    func isNostrDMRelayConnected() -> Bool
    func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID)
    func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID)
    func broadcastGroupMessagePayload(_ payload: Data)
    func sendGroupInviteViaNostr(_ payload: Data, to peerID: PeerID)
    func sendGroupInviteViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String)
    func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID)
    func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String)
    func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID)
    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String)
    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor (Bool) -> Void
    )

    // MARK: Conversation intents (group chats are direct-keyed)
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool
    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String)
    func markPrivateChatUnread(_ peerID: PeerID)
    func removePrivateChat(_ peerID: PeerID)
    func startPrivateChat(with peerID: PeerID)
    func endPrivateChat()
    func addSystemMessage(_ content: String)
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID)
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID)
}

extension ChatGroupContext {
    var groupOutboxStore: GroupOutboxStore? { nil }
    func senderNostrPubkeyHex(for peerID: PeerID) -> String? { nil }
    func nostrReachablePeerID(forFingerprint fingerprint: String) -> PeerID? { nil }
    func myNostrPubkeyHex() -> String? { nil }
    func currentNostrIdentity() -> NostrIdentity? { nil }
    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? { nil }
    func isNostrDMRelayConnected() -> Bool { true }
    func sendGroupInviteViaNostr(_ payload: Data, to peerID: PeerID) {}
    func sendGroupInviteViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {}
    func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID) {}
    func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {}
    func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID) {}
    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {}
    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        sendGroupMessageViaNostr(payload, toPubkeyHex: pubkeyHex)
        completion(true)
    }
    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) {}
}

extension ChatViewModel: ChatGroupContext {
    // `nickname`, `myPeerID`, `selectedPrivateChatPeer`, `groupStore`,
    // `getPeerIDForNickname(_:)`, `isPeerConnected(_:)`, `peerNickname(for:)`,
    // `appendPrivateMessage(_:to:)`, `markPrivateChatUnread(_:)`,
    // `removePrivateChat(_:)`, `startPrivateChat(with:)`,
    // `addSystemMessage(_:)`, `addLocalPrivateSystemMessage(_:to:)`,
    // `notifyUIChanged()`, and `notifyPrivateMessage(from:message:peerID:)`
    // are shared requirements with the other contexts or satisfied by
    // existing `ChatViewModel` members. The members below flatten nested
    // service accesses into intent-named calls.

    func myNoiseFingerprint() -> String {
        meshService.noiseIdentityFingerprint()
    }

    func mySigningPublicKey() -> Data {
        meshService.noiseSigningPublicKeyData()
    }

    func signWithNoiseKey(_ data: Data) -> Data? {
        meshService.noiseSignData(data)
    }

    func meshFingerprint(for peerID: PeerID) -> String? {
        if let live = meshService.getFingerprint(for: peerID) {
            return live
        }
        // Full 64-hex Noise key (used by Nostr-delivered group state and offline favorites)
        if let noiseKey = peerID.noiseKey {
            return noiseKey.sha256Fingerprint()
        }
        return nil
    }

    /// The persisted, signature-verified identity behind a short mesh peer
    /// ID or a full 64-hex Noise key (for Nostr/invited contacts).
    func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? {
        guard let fingerprint = meshFingerprint(for: peerID) else { return nil }
        let lookupPeerID = peerID.noiseKey != nil
            ? PeerID(str: String(fingerprint.prefix(16)))
            : peerID
        let candidates = identityManager.getCryptoIdentitiesByPeerIDPrefix(lookupPeerID)
        guard let identity = candidates.first(where: { $0.fingerprint == fingerprint }),
              let signingKey = identity.signingPublicKey else { return nil }
        return (fingerprint, signingKey)
    }

    /// Short mesh peer IDs are the fingerprint's first 16 hex chars, so the
    /// connected peer for a roster fingerprint is a direct derivation.
    func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? {
        let shortID = PeerID(str: String(fingerprint.prefix(16)))
        return meshService.isPeerConnected(shortID) ? shortID : nil
    }

    func nostrReachablePeerID(forFingerprint fingerprint: String) -> PeerID? {
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites {
            guard rel.isMutual && rel.hasValidNostrPublicKey,
                  noiseKey.sha256Fingerprint() == fingerprint else { continue }
            return PeerID(hexData: noiseKey)
        }
        for (noiseKey, route) in nostrPeerRouteStore.routes where noiseKey.sha256Fingerprint() == fingerprint {
            guard !identityManager.isBlocked(fingerprint: fingerprint),
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) else { continue }
            return PeerID(hexData: noiseKey)
        }
        return nil
    }

    func myNostrPubkeyHex() -> String? {
        try? idBridge.getCurrentNostrIdentity()?.publicKeyHex
    }

    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? {
        if fingerprint == myNoiseFingerprint() {
            return myNostrPubkeyHex()
        }
        // Prefer mutual favorites, then verified mutual-DM contact routes, then
        // any stored favorite with a validated Nostr pubkey (e.g. friend invite).
        var fallbackHex: String?
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites {
            guard noiseKey.sha256Fingerprint() == fingerprint,
                  let hex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey) else { continue }
            if rel.isMutual {
                return hex
            }
            fallbackHex = fallbackHex ?? hex
        }
        for (noiseKey, route) in nostrPeerRouteStore.routes where noiseKey.sha256Fingerprint() == fingerprint {
            guard !identityManager.isBlocked(fingerprint: fingerprint),
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) else { continue }
            return route.nostrPubkeyHex
        }
        return fallbackHex
    }

    /// Resolves the best Nostr x-only pubkey (64-hex) for a group member:
    /// local favorites first, then creator-distributed or message-learned
    /// `member.nostrPubkeyHex`. Shared by sending and transport-status UI so
    /// both always agree on whether a member is Nostr-routable.
    func resolvedNostrPubkeyHex(for member: GroupMember) -> String? {
        if let known = nostrPubkeyHex(forFingerprint: member.fingerprint) {
            return known
        }
        return FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex)
    }

    func senderNostrPubkeyHex(for peerID: PeerID) -> String? {
        fullNostrHex(forSenderPeerID: peerID)
    }

    func isNostrDMRelayConnected() -> Bool {
        networkActivationAllowed
            && NetworkActivationService.shared.activationAllowed
            && (messageRouter.nostrTransport?.hasConnectedDMRelay ?? NostrRelayManager.shared.isDMRelayConnected)
    }

    func isFingerprintBlocked(_ fingerprint: String) -> Bool {
        identityManager.isBlocked(fingerprint: fingerprint)
    }

    /// Group state rides both the mesh's Noise sessions and Nostr gift-wraps.
    private var groupTransport: MeshGroupMessaging? { meshService as? MeshGroupMessaging }

    func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) {
        groupTransport?.sendGroupInvite(payload, to: peerID)
    }

    func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) {
        groupTransport?.sendGroupKeyUpdate(payload, to: peerID)
    }

    func broadcastGroupMessagePayload(_ payload: Data) {
        groupTransport?.broadcastGroupMessage(payload)
    }

    func sendGroupInviteViaNostr(_ payload: Data, to peerID: PeerID) {
        messageRouter.nostrTransport?.sendGroupInvite(payload, to: peerID)
    }

    func sendGroupInviteViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
        messageRouter.nostrTransport?.sendGroupInvite(payload, toPubkeyHex: pubkeyHex)
    }

    func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID) {
        messageRouter.nostrTransport?.sendGroupKeyUpdate(payload, to: peerID)
    }

    func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
        messageRouter.nostrTransport?.sendGroupKeyUpdate(payload, toPubkeyHex: pubkeyHex)
    }

    func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID) {
        messageRouter.nostrTransport?.sendGroupMessage(payload, to: peerID)
    }

    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
        messageRouter.nostrTransport?.sendGroupMessage(payload, toPubkeyHex: pubkeyHex)
    }

    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let nostrTransport = messageRouter.nostrTransport else {
            completion(false)
            return
        }
        nostrTransport.sendGroupMessageConfirmed(payload, toPubkeyHex: pubkeyHex, completion: completion)
    }

    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) {
        _ = conversations.setDeliveryStatus(status, forMessageID: messageID)
    }

    // MARK: CommandContextProvider group commands (parsed by CommandProcessor)

    func groupCreate(named name: String) -> CommandResult {
        groupCoordinator.createGroup(named: name)
    }

    func groupInvite(nickname: String) -> CommandResult {
        groupCoordinator.inviteMember(nickname: nickname)
    }

    func groupRemove(nickname: String) -> CommandResult {
        groupCoordinator.removeMember(nickname: nickname)
    }

    func groupLeave() -> CommandResult {
        groupCoordinator.leaveGroup()
    }

    func groupList() -> CommandResult {
        groupCoordinator.listGroups()
    }
}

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
        guard group.creatorFingerprint == context.myNoiseFingerprint() else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        guard let peerID = context.getPeerIDForNickname(nickname) else {
            return .error(message: String(
                format: String(localized: "system.group.peer_not_found", comment: "Error when the invitee nickname is unknown; placeholder is the nickname"),
                locale: .current,
                nickname
            ))
        }
        guard let identity = context.cryptoIdentity(for: peerID) else {
            return .error(message: String(
                format: String(localized: "system.group.peer_identity_unknown", comment: "Error when the invitee's verified identity is unavailable; placeholder is the nickname"),
                locale: .current,
                nickname
            ))
        }
        let meshReachable = context.isPeerConnected(peerID)
        let nostrPeerID = context.nostrReachablePeerID(forFingerprint: identity.fingerprint)
        let nostrPubkeyHex = context.nostrPubkeyHex(forFingerprint: identity.fingerprint)
        guard meshReachable || nostrPeerID != nil || nostrPubkeyHex != nil else {
            return .error(message: String(
                format: String(localized: "system.group.peer_not_connected", comment: "Error when the invitee is not connected over mesh; placeholder is the nickname"),
                locale: .current,
                nickname
            ))
        }
        guard !group.isMember(fingerprint: identity.fingerprint) else {
            return .error(message: String(
                format: String(localized: "system.group.already_member", comment: "Error when the invitee is already a member; placeholder is the nickname"),
                locale: .current,
                nickname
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
            nickname: context.peerNickname(for: peerID) ?? nickname,
            nostrPubkeyHex: nostrPubkeyHex
        )
        // Rotate the key (epoch + 1) on every roster change, not just removals.
        // A monotonically increasing epoch per roster gives the receiver a
        // strict ordering: two out-of-order invite states can no longer share
        // an epoch and last-writer-wins a just-added member back out.
        let members = enrichedRoutingMembers(group.members + [newMember])
        guard let (updated, key) = context.groupStore.rotateKey(groupID: group.groupID, members: members),
              let payload = signedStatePayload(for: updated, key: key) else {
            return .error(message: String(localized: "system.group.invite_failed", comment: "Error when building or signing a group invite fails"))
        }

        if meshReachable {
            context.sendGroupInvitePayload(payload, to: peerID)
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
            nickname,
            updated.name
        ))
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
        guard group.creatorFingerprint == context.myNoiseFingerprint() else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        guard let member = group.members.first(where: { $0.nickname.caseInsensitiveCompare(nickname) == .orderedSame }) else {
            return .error(message: String(
                format: String(localized: "system.group.member_not_found", comment: "Error when the member to remove is not in the roster; placeholder is the nickname"),
                locale: .current,
                nickname
            ))
        }
        guard member.fingerprint != group.creatorFingerprint else {
            return .error(message: String(localized: "system.group.cannot_remove_creator", comment: "Error when the creator tries to remove themselves"))
        }

        let remaining = enrichedRoutingMembers(group.members.filter { $0.fingerprint != member.fingerprint })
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

    func leaveGroup() -> CommandResult {
        guard let group = selectedGroup() else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        // Close the chat window first so the confirmation message doesn't
        // resurrect the conversation we're about to remove.
        context.endPrivateChat()
        context.removePrivateChat(group.peerID)
        context.groupOutboxStore?.removeGroup(withID: group.groupID)
        context.groupStore.removeGroup(withID: group.groupID)
        return .success(message: String(
            format: String(localized: "system.group.left", comment: "System message after leaving a group; placeholder is the group name"),
            locale: .current,
            group.name
        ))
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
        guard group.creatorFingerprint == context.myNoiseFingerprint() else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        let displayName = context.peerNickname(for: peerID) ?? peerID.id
        guard let identity = context.cryptoIdentity(for: peerID) else {
            return .error(message: String(
                format: String(localized: "system.group.peer_identity_unknown", comment: "Error when the invitee's verified identity is unavailable; placeholder is the nickname"),
                locale: .current,
                displayName
            ))
        }
        let meshPeerID = context.connectedPeerID(forFingerprint: identity.fingerprint)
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
            nickname: displayName,
            nostrPubkeyHex: nostrPubkeyHex
        )
        let members = enrichedRoutingMembers(group.members + [newMember])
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

    func removeMember(fingerprint: String, from groupPeerID: PeerID) -> CommandResult {
        guard let group = context.groupStore.group(for: groupPeerID) else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        guard group.creatorFingerprint == context.myNoiseFingerprint() else {
            return .error(message: String(localized: "system.group.creator_only", comment: "Error when a non-creator attempts a creator-only group action"))
        }
        guard let member = group.members.first(where: { $0.fingerprint == fingerprint }) else {
            return .error(message: String(localized: "system.group.member_not_found", comment: "Error when the member to remove is not in the roster"))
        }
        guard member.fingerprint != group.creatorFingerprint else {
            return .error(message: String(localized: "system.group.cannot_remove_creator", comment: "Error when the creator tries to remove themselves"))
        }
        let remaining = enrichedRoutingMembers(group.members.filter { $0.fingerprint != member.fingerprint })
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

    func leaveGroup(peerID groupPeerID: PeerID) -> CommandResult {
        guard let group = context.groupStore.group(for: groupPeerID) else {
            return .error(message: String(localized: "system.group.not_in_group", comment: "Error when a group command requires an open group chat"))
        }
        if context.selectedPrivateChatPeer == group.peerID {
            context.endPrivateChat()
        }
        context.removePrivateChat(group.peerID)
        context.groupOutboxStore?.removeGroup(withID: group.groupID)
        context.groupStore.removeGroup(withID: group.groupID)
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
        // the encrypted group envelope so BLE-formed groups seamlessly gain
        // Nostr delivery without allowing another group member to substitute
        // or hijack routes.
        if let learnedNostrHex = plaintext.senderNostrPubkeyHex {
            let claimedByAnotherMember = group.members.contains {
                $0.fingerprint != member.fingerprint
                    && FavoritesPersistenceService.nostrPubkeyHex(from: $0.nostrPubkeyHex) == learnedNostrHex
            }
            if !claimedByAnotherMember,
               context.groupStore.updateMemberNostrPubkeys(
                   groupID: group.groupID,
                   updates: [member.fingerprint: learnedNostrHex],
                   overwriteExisting: false
               ) {
                flushPendingNostrDeliveries()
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

        guard context.appendPrivateMessage(message, to: groupPeerID) else { return }

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == groupPeerID
        if !isViewing {
            context.markPrivateChatUnread(groupPeerID)
            let isRecent = Date().timeIntervalSince(messageDate) < 30
            if isRecent {
                context.notifyPrivateMessage(
                    from: "\(senderName) @ \(group.name)",
                    message: plaintext.content,
                    peerID: groupPeerID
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

    func enrichedRoutingMembers(_ members: [GroupMember], preserving existing: [GroupMember] = []) -> [GroupMember] {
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
        GroupStatePayload.makeSigned(group: group, key: key) { [weak context] data in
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
        // The Noise/Nostr session authenticated `peerID`; require that the
        // authenticated peer IS the creator whose key signed the state, so a
        // member can't re-invite or rotate on the creator's behalf. For an
        // existing group receiving a Nostr key update from a non-favorite
        // creator, match the full Nostr sender pubkey against the pinned
        // creator's `nostrPubkeyHex` (the creator's Ed25519 signature and
        // stored-creator pin are still enforced below).
        let senderFingerprint: String? = {
            if let direct = context.meshFingerprint(for: peerID) {
                return direct
            }
            if let existing,
               let senderNostrHex = context.senderNostrPubkeyHex(for: peerID)?.lowercased(),
               let creatorNostrHex = existing.creator?.nostrPubkeyHex?.lowercased(),
               senderNostrHex == creatorNostrHex {
                return existing.creatorFingerprint
            }
            return nil
        }()
        guard let senderFingerprint,
              senderFingerprint == state.creatorFingerprint else {
            SecureLogger.warning("Dropping group state from non-creator \(peerID.id.prefix(8))…", category: .security)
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
        guard state.verifyCreatorSignature() else {
            SecureLogger.warning("Dropping group state with invalid creator signature", category: .security)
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
            preserving: existing?.members ?? []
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
            context.notifyPrivateMessage(from: inviter, message: notice, peerID: sanitizedGroup.peerID)
        } else if isInvite == false, let existing, state.epoch > existing.epoch {
            SecureLogger.info("Group '\(trimmedName)' rotated to epoch \(state.epoch)", category: .session)
        }
    }
}
