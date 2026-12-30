import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatGroupCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap. Group chats are keyed like direct chats
/// (virtual "group_" peer IDs), so the conversation intents below reuse the
/// private-chat store operations.
@MainActor
protocol ChatGroupContext: AnyObject {
    // MARK: Identity & state
    var nickname: String { get }
    var myPeerID: PeerID { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var isAppActive: Bool { get }
    var isStealthMode: Bool { get }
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
    /// The Ed25519 signing key this device holds itself for the identity with
    /// this Noise fingerprint, from that peer's own announce, if any.
    func knownSigningKey(forFingerprint fingerprint: String) -> Data?
    /// Whether the user has blocked the identity with this Noise fingerprint.
    func isFingerprintBlocked(_ fingerprint: String) -> Bool
    /// Whether an unsolicited invite sent by `fingerprint` counts as locally consented.
    func isTrustedGroupInviter(_ fingerprint: String) -> Bool

    // MARK: Transport
    func isNostrDMRelayConnected() -> Bool
    func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID)
    func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID)
    func broadcastGroupMessagePayload(_ payload: Data)
    /// Sends group state, which carries the group key, to `member.nostrPubkeyHex`.
    /// The caller sets that to `keyDeliveryNostrPubkeyHex(for:inGroup:)`.
    func sendGroupStateViaNostrConfirmed(
        _ payload: Data,
        kind: GroupStore.PendingKeyDelivery.Kind,
        to member: GroupMember,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    )
    func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID)
    func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String)
    func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID)
    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String)
    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    )

    // MARK: Conversation intents (group chats are direct-keyed)
    func privateMessages(for peerID: PeerID) -> [BitchatMessage]
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool
    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String)
    func markPrivateChatUnread(_ peerID: PeerID)
    func markPrivateChatUnread(_ peerID: PeerID, firstUnreadMessageID: String?)
    func cancelOutgoingMediaSends(forPeerID peerID: PeerID)
    func removePrivateChat(_ peerID: PeerID)
    func startPrivateChat(with peerID: PeerID)
    func endPrivateChat()
    func addSystemMessage(_ content: String)
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID)
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID)
    func notifyGroupMessage(from senderName: String, groupName: String, message: String, groupPeerID: PeerID, isCatchUp: Bool)
    func notifyGroupInvite(from inviterName: String, groupName: String, notice: String, groupPeerID: PeerID)
    /// Reconciles an inbound group audio marker against an already-streamed
    /// live PTT burst bubble so nearby group listeners never see a duplicate row.
    func absorbFinalizedGroupVoiceNote(_ message: BitchatMessage, in groupPeerID: PeerID) -> Bool
}

extension ChatGroupContext {
    /// Resolves the best Nostr x-only pubkey (64-hex) for a group member:
    /// local favorites first, then creator-distributed or message-learned
    /// `member.nostrPubkeyHex`. Shared by sending and transport-status UI so
    /// both always agree on whether a member is Nostr-routable. It routes
    /// sealed group messages only: the group key goes to
    /// `keyDeliveryNostrPubkeyHex(for:inGroup:)`.
    func resolvedNostrPubkeyHex(for member: GroupMember) -> String? {
        if let known = nostrPubkeyHex(forFingerprint: member.fingerprint) {
            return known
        }
        return FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex)
    }

    /// The Nostr key that may be sent the group key for `member`. Any admin
    /// writes the roster, so the Nostr key in a roster entry is not enough:
    /// an admin could put its own key there and keep receiving the group key
    /// after it is removed. A key counts when this device maps it to the
    /// member itself, or when the member proved it with its signing key. An
    /// admin writes the roster's signing keys too, so a proof counts only
    /// when this device holds the same signing key for the member's identity.
    func keyDeliveryNostrPubkeyHex(for member: GroupMember, inGroup groupID: Data) -> String? {
        if let known = nostrPubkeyHex(forFingerprint: member.fingerprint) {
            return known
        }
        guard knownSigningKey(forFingerprint: member.fingerprint) == member.signingKey else { return nil }
        return groupStore.verifiedMemberNostrPubkeyHex(inGroup: groupID, member: member)
    }

    func markPrivateChatUnread(_ peerID: PeerID, firstUnreadMessageID: String?) {
        markPrivateChatUnread(peerID)
    }
    func privateMessages(for peerID: PeerID) -> [BitchatMessage] { [] }
    func notifyGroupMessage(from senderName: String, groupName: String, message: String, groupPeerID: PeerID, isCatchUp: Bool) {
        notifyPrivateMessage(from: "\(senderName) @ \(groupName)", message: message, peerID: groupPeerID)
    }
    func notifyGroupInvite(from inviterName: String, groupName: String, notice: String, groupPeerID: PeerID) {
        notifyPrivateMessage(from: inviterName, message: notice, peerID: groupPeerID)
    }
    var isStealthMode: Bool { PrivacyModeSettings.mode == .stealth }
    var groupOutboxStore: GroupOutboxStore? { nil }
    func senderNostrPubkeyHex(for peerID: PeerID) -> String? { nil }
    func nostrReachablePeerID(forFingerprint fingerprint: String) -> PeerID? { nil }
    func isTrustedGroupInviter(_ fingerprint: String) -> Bool { false }
    func myNostrPubkeyHex() -> String? { nil }
    func currentNostrIdentity() -> NostrIdentity? { nil }
    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? { nil }
    func knownSigningKey(forFingerprint fingerprint: String) -> Data? { nil }
    func isNostrDMRelayConnected() -> Bool { true }
    func sendGroupStateViaNostrConfirmed(
        _ payload: Data,
        kind: GroupStore.PendingKeyDelivery.Kind,
        to member: GroupMember,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) { completion(false) }
    func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID) {}
    func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {}
    func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID) {}
    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {}
    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        sendGroupMessageViaNostr(payload, toPubkeyHex: pubkeyHex)
        completion(true)
    }
    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) {}
    func absorbFinalizedGroupVoiceNote(_ message: BitchatMessage, in groupPeerID: PeerID) -> Bool { false }
}

extension ChatViewModel: ChatGroupContext {
    // `nickname`, `myPeerID`, `selectedPrivateChatPeer`, `groupStore`,
    // `getPeerIDForNickname(_:)`, `isPeerConnected(_:)`, `peerNickname(for:)`,
    // `appendPrivateMessage(_:to:)`, `markPrivateChatUnread(_:)`,
    // `removePrivateChat(_:)`, `startPrivateChat(with:)`,
    // `addSystemMessage(_:)`, `addLocalPrivateSystemMessage(_:to:)`,
    // and `notifyPrivateMessage(from:message:peerID:)`
    // are shared requirements with the other contexts or satisfied by
    // existing `ChatViewModel` members. The members below flatten nested
    // service accesses into intent-named calls.

    func myNoiseFingerprint() -> String {
        meshService.noiseIdentityFingerprint()
    }

    func notifyGroupMessage(
        from senderName: String,
        groupName: String,
        message: String,
        groupPeerID: PeerID,
        isCatchUp: Bool
    ) {
        guard !isConversationMuted(for: groupPeerID, in: userDefaults) else { return }
        notificationService.sendGroupMessageNotification(
            from: senderName,
            groupName: groupName,
            message: message,
            groupPeerID: groupPeerID,
            isCatchUp: isCatchUp,
            forceRedact: !allowsEncryptedMediaDiskCache(for: groupPeerID)
        )
    }

    func notifyGroupInvite(
        from _: String,
        groupName: String,
        notice: String,
        groupPeerID: PeerID
    ) {
        guard !isConversationMuted(for: groupPeerID, in: userDefaults) else { return }
        notificationService.sendGroupInviteNotification(
            groupName: groupName,
            notice: notice,
            groupPeerID: groupPeerID,
            forceRedact: !allowsEncryptedMediaDiskCache(for: groupPeerID)
        )
    }

    func mySigningPublicKey() -> Data {
        meshService.noiseSigningPublicKeyData()
    }

    func signWithNoiseKey(_ data: Data) -> Data? {
        meshService.noiseSignData(data)
    }

    func meshFingerprint(for peerID: PeerID) -> String? {
        // Full 64-hex Noise key (used by Nostr-delivered group state and offline favorites)
        if let noiseKey = peerID.noiseKey {
            return noiseKey.sha256Fingerprint()
        }
        if let sessionKey = meshService.noiseSessionPublicKeyData(for: peerID),
           sessionKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return sessionKey.sha256Fingerprint()
        }
        return meshService.getFingerprint(for: peerID)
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

    private func unblockedContactRecords(
        forFingerprint fingerprint: String
    ) -> (
        favorite: (noiseKey: Data, relationship: FavoritesPersistenceService.FavoriteRelationship)?,
        route: NostrPeerRouteStore.Route?
    )? {
        guard !identityManager.isBlocked(fingerprint: fingerprint) else { return nil }
        let favorite = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint)
        if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: favorite?.relationship.peerNostrPublicKey),
           identityManager.isNostrBlocked(pubkeyHexLowercased: hex) {
            return nil
        }
        let route = nostrPeerRouteStore.route(forFingerprint: fingerprint)
        if let route, identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) {
            return nil
        }
        return (favorite, route)
    }

    func nostrReachablePeerID(forFingerprint fingerprint: String) -> PeerID? {
        guard let records = unblockedContactRecords(forFingerprint: fingerprint) else { return nil }
        if let favorite = records.favorite,
           favorite.relationship.isMutual,
           favorite.relationship.hasValidNostrPublicKey {
            return PeerID(hexData: favorite.noiseKey)
        }
        if !isStealthMode, let route = records.route {
            return PeerID(hexData: route.peerNoisePublicKey)
        }
        return nil
    }

    func isTrustedGroupInviter(_ fingerprint: String) -> Bool {
        guard let records = unblockedContactRecords(forFingerprint: fingerprint) else { return false }
        if records.favorite?.relationship.isFavorite == true {
            return true
        }
        return !isStealthMode && records.route != nil
    }

    func myNostrPubkeyHex() -> String? {
        try? idBridge.getCurrentNostrIdentity()?.publicKeyHex
    }

    func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? {
        if fingerprint == myNoiseFingerprint() {
            return myNostrPubkeyHex()
        }
        // Prefer mutual favorites, then verified mutual-DM contact routes, then
        // explicitly added favorites (`isFavorite == true`, never unsolicited
        // one-sided `theyFavoritedUs` entries).
        var fallbackHex: String?
        if let entry = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint),
           let hex = FavoritesPersistenceService.nostrPubkeyHex(from: entry.relationship.peerNostrPublicKey) {
            if entry.relationship.isMutual {
                return hex
            }
            if entry.relationship.isFavorite {
                fallbackHex = hex
            }
        }
        if let route = nostrPeerRouteStore.route(forFingerprint: fingerprint),
           !identityManager.isBlocked(fingerprint: fingerprint),
           !identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) {
            return route.nostrPubkeyHex
        }
        return fallbackHex
    }

    func knownSigningKey(forFingerprint fingerprint: String) -> Data? {
        let shortID = PeerID(str: String(fingerprint.prefix(16)))
        return identityManager.getCryptoIdentitiesByPeerIDPrefix(shortID)
            .first { $0.fingerprint == fingerprint }?
            .signingPublicKey
    }

    func senderNostrPubkeyHex(for peerID: PeerID) -> String? {
        fullNostrHex(forSenderPeerID: peerID)
    }

    func isNostrDMRelayConnected() -> Bool {
        networkActivationAllowed
            && isNostrActivationAllowed()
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

    func sendGroupStateViaNostrConfirmed(
        _ payload: Data,
        kind: GroupStore.PendingKeyDelivery.Kind,
        to member: GroupMember,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        guard networkActivationAllowed,
              isNostrActivationAllowed(),
              let transport = messageRouter.nostrTransport,
              let recipientHex = FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex) else {
            completion(false)
            return
        }
        transport.sendGroupPacketConfirmed(payload, toPubkeyHex: recipientHex, stateKind: kind, completion: completion)
    }

    func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID) {
        guard networkActivationAllowed, isNostrActivationAllowed() else { return }
        messageRouter.nostrTransport?.sendGroupKeyUpdate(payload, to: peerID)
    }

    func sendGroupKeyUpdateViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
        guard networkActivationAllowed, isNostrActivationAllowed() else { return }
        messageRouter.nostrTransport?.sendGroupKeyUpdate(payload, toPubkeyHex: pubkeyHex)
    }

    func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID) {
        guard networkActivationAllowed, isNostrActivationAllowed() else { return }
        messageRouter.nostrTransport?.sendGroupMessage(payload, to: peerID)
    }

    func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
        guard networkActivationAllowed, isNostrActivationAllowed() else { return }
        messageRouter.nostrTransport?.sendGroupMessage(payload, toPubkeyHex: pubkeyHex)
    }

    func sendGroupMessageViaNostrConfirmed(
        _ payload: Data,
        toPubkeyHex pubkeyHex: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        guard networkActivationAllowed,
              isNostrActivationAllowed(),
              let nostrTransport = messageRouter.nostrTransport else {
            completion(false)
            return
        }
        nostrTransport.sendGroupPacketConfirmed(payload, toPubkeyHex: pubkeyHex, completion: completion)
    }

    func setPrivateMessageDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) {
        _ = conversations.setDeliveryStatus(status, forMessageID: messageID)
    }

    func cancelOutgoingMediaSends(forPeerID peerID: PeerID) {
        mediaTransferCoordinator.cancelPendingImagePreparations(forPeerID: peerID)
        for message in outgoingMediaMessages(in: privateMessages(for: peerID)) {
            mediaTransferCoordinator.cancelMediaTransferForConversationClear(messageID: message.id)
            mediaTransferCoordinator.cleanupOutgoingLocalFile(forMessage: message)
        }
    }

    func absorbFinalizedGroupVoiceNote(_ message: BitchatMessage, in groupPeerID: PeerID) -> Bool {
        liveVoiceCoordinator.absorbFinalizedVoiceNote(message, groupPeerID: groupPeerID)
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
