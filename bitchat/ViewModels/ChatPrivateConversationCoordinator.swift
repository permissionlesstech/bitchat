import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatPrivateConversationCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` exemplar: the coordinator depends on the
/// minimal context it actually uses instead of holding an `unowned` back-ref
/// to the whole `ChatViewModel`. This keeps the coordinator independently
/// testable (see `ChatPrivateConversationCoordinatorContextTests`) and makes
/// its true dependencies explicit. The surface is intentionally large — it
/// documents the coordinator's real coupling to private-chat state, peer
/// identity, and the routing/ack transports.
@MainActor
protocol ChatPrivateConversationContext: ChatIdentityContext, ChatDirectMessageStoreContext {
    // MARK: Conversation state
    var privateChats: [PeerID: [BitchatMessage]] { get }
    var sentReadReceipts: Set<String> { get }
    var selectedPrivateChatPeer: PeerID? { get }
    /// Whether the app is currently active in the foreground. A DM left open
    /// while the app is backgrounded or the phone is locked must not emit
    /// instant read receipts or suppress notifications.
    var isAppActive: Bool { get }
    /// Whether the user's current privacy posture allows emitting read receipts.
    var sendReadReceiptsEnabled: Bool { get }
    var nostrKeyMapping: [PeerID: String] { get }

    // MARK: Conversation store intents
    /// Replace-or-append a private message by ID, keeping its position.
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID)
    /// Applies a delivery status by message ID; returns `false` when the
    /// message is unknown or the update would downgrade the status.
    @discardableResult
    func setPrivateDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, peerID: PeerID) -> Bool
    func markPrivateChatUnread(_ peerID: PeerID)
    /// Moves all messages from `oldPeerID`'s chat into `newPeerID`'s chat
    /// (dedup by ID, order preserved, unread carried, old chat removed).
    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID)
    /// Reconciles the destination peer ID's disappearing timer with the source
    /// without removing the source (partial migrations).
    func reconcileDisappearingTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID)
    /// Stores a cryptographically verified identity bundle received in a remote
    /// `[FAVORITED]` invite acceptance notification.
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite)
    /// `true` when any private chat contains a message with `messageID`.
    func privateChatsContainMessage(withID messageID: String) -> Bool
    /// `true` only when `messageID` is one of our outgoing messages in at least
    /// one of the authenticated peer's conversation aliases.
    func isOutgoingPrivateMessage(_ messageID: String, toAny peerIDs: Set<PeerID>) -> Bool

    /// Records that a read receipt is being sent for `messageID`.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool
    /// Records that a GeoDM delivery ACK is being sent for `messageID`.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @discardableResult
    func markGeoDeliveryAckSent(_ messageID: String) -> Bool
    /// Moves the open private chat to `newPeerID` when the current selection is
    /// one of the peer IDs being migrated away.
    func handOffSelectedPrivateChat(from oldPeerIDs: [PeerID], to newPeerID: PeerID)

    // MARK: Peers & identity
    func peerNickname(for peerID: PeerID) -> String?
    func isPeerConnected(_ peerID: PeerID) -> Bool
    func isPeerReachable(_ peerID: PeerID) -> Bool
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func noisePublicKey(for peerID: PeerID) -> Data?
    /// Resolves the ephemeral (short) peer ID for a known Noise public key, if connected.
    func ephemeralPeerID(forNoiseKey noiseKey: Data) -> PeerID?
    func getPeerIDForNickname(_ nickname: String) -> PeerID?
    func getFingerprint(for peerID: PeerID) -> String?
    func storedFingerprint(for peerID: PeerID) -> String?
    func clearStoredFingerprint(for peerID: PeerID)

    // MARK: Nostr identity
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity
    /// Whether at least one default (DM-capable) Nostr relay is connected right
    /// now. Prevents offline mutual-favorite DMs from falsely showing `.sent`
    /// while they are actually queued in the outbox waiting for internet.
    var isNostrRelayConnected: Bool { get }

    // MARK: Routing & acknowledgements
    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String)
    /// Confirms an authenticated delivery/read acknowledgement so the router
    /// stops retaining the original private message for resend. The peer
    /// aliases scope the removal to the authenticated sender.
    @discardableResult
    func markMessageDelivered(_ messageID: String, for peerIDs: [PeerID]) -> Bool
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool
    func sendMeshReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID)
    func sendGeohashPrivateMessage(_ content: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, messageID: String)
    func sendGeohashDeliveryAck(for messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity)
    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity)

    // MARK: System messages
    func addMeshOnlySystemMessage(_ content: String)
    /// Appends a local-only system line into a specific private thread —
    /// errors about a DM belong in that DM, not on the active timeline.
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID)

    // MARK: Favorites & notifications
    /// The persisted favorite relationship for the peer's Noise static key, if any.
    func favoriteRelationship(forNoiseKey noiseKey: Data) -> FavoritesPersistenceService.FavoriteRelationship?
    /// The persisted favorite relationship resolved from a short 16-hex mesh
    /// peer ID (matched against the IDs derived from stored noise keys).
    func favoriteRelationship(forPeerID peerID: PeerID) -> FavoritesPersistenceService.FavoriteRelationship?
    /// Fast reverse lookup from a Nostr pubkey (hex or npub) to an existing
    /// favorite's Noise static key (prevents cross-peer `npub` hijacking).
    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data?
    /// Our own 32-byte Noise static public key (used to reject self-favorites).
    func myNoisePublicKey() -> Data
    /// Persists that the peer favorited/unfavorited us (favorites store write).
    func updatePeerFavoritedUs(noiseKey: Data, favorited: Bool, nickname: String, nostrPublicKey: String?)
    /// Posts the incoming-private-message local notification.
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID)
}

extension ChatPrivateConversationContext {
    var sendReadReceiptsEnabled: Bool { true }
    var isNostrRelayConnected: Bool { true }
    func reconcileDisappearingTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID) {}
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite) {}
    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? { nil }
    func myNoisePublicKey() -> Data { Data() }
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        sendMeshReadReceipt(receipt, to: peerID)
        return true
    }
    func isOutgoingPrivateMessage(_ messageID: String, toAny peerIDs: Set<PeerID>) -> Bool {
        peerIDs.contains { peerID in
            privateMessages(for: peerID).contains { message in
                message.id == messageID && message.senderPeerID == myPeerID
            }
        }
    }
}

extension ChatViewModel: ChatPrivateConversationContext {
    // `privateChats` and `notifyUIChanged()` are shared requirements with
    // `ChatDeliveryContext`; the single-writer intent ops (`markReadReceiptSent`,
    // `markGeoDeliveryAckSent`, `handOffSelectedPrivateChat`) live next to their
    // backing state in `ChatViewModel`. The remaining state members are
    // satisfied by existing `ChatViewModel` properties and methods.

    var myPeerID: PeerID { meshService.myPeerID }

    func peerNickname(for peerID: PeerID) -> String? {
        meshService.peerNickname(peerID: peerID)
    }

    func isPeerConnected(_ peerID: PeerID) -> Bool {
        meshService.isPeerConnected(peerID)
    }

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        meshService.isPeerReachable(peerID)
    }

    func noisePublicKey(for peerID: PeerID) -> Data? {
        unifiedPeerService.getPeer(by: peerID)?.noisePublicKey
    }

    func ephemeralPeerID(forNoiseKey noiseKey: Data) -> PeerID? {
        unifiedPeerService.peers.first(where: {
            $0.noisePublicKey == noiseKey && $0.peerID.isShort && ($0.isConnected || $0.isReachable)
        })?.peerID
    }

    func myNoisePublicKey() -> Data {
        meshService.noiseStaticPublicKeyData()
    }

    func storedFingerprint(for peerID: PeerID) -> String? {
        peerIDToPublicKeyFingerprint[peerID]
    }

    func clearStoredFingerprint(for peerID: PeerID) {
        peerIdentityStore.setFingerprint(nil, for: peerID)
    }

    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        identityManager.isNostrBlocked(pubkeyHexLowercased: pubkeyHexLowercased)
    }

    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        if let cached = cachedGeohashIdentity, cached.geohash == geohash {
            return cached.identity
        }
        let identity = try idBridge.deriveIdentity(forGeohash: geohash)
        cachedGeohashIdentity = (geohash, identity)
        return identity
    }

    func currentNostrIdentity() -> NostrIdentity? {
        try? idBridge.getCurrentNostrIdentity()
    }

    var isNostrRelayConnected: Bool {
        NostrRelayManager.shared.isDMRelayConnected
    }

    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        messageRouter.sendPrivate(content, to: peerID, recipientNickname: recipientNickname, messageID: messageID)
    }

    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        messageRouter.sendReadReceipt(receipt, to: peerID)
    }

    @discardableResult
    func markMessageDelivered(_ messageID: String, for peerIDs: [PeerID]) -> Bool {
        messageRouter.markDelivered(messageID, for: peerIDs)
    }

    func routeFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        messageRouter.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
    }

    func sendMeshReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {
        meshService.sendReadReceipt(receipt, to: peerID)
    }

    func sendGeohashPrivateMessage(_ content: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, messageID: String) {
        makeGeohashNostrTransport().sendPrivateMessageGeohash(
            content: content,
            toRecipientHex: recipientHex,
            from: identity,
            messageID: messageID
        )
    }

    func sendGeohashDeliveryAck(for messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity) {
        makeGeohashNostrTransport().sendDeliveryAckGeohash(for: messageID, toRecipientHex: recipientHex, from: identity)
    }

    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity) {
        makeGeohashNostrTransport().sendReadReceiptGeohash(messageID, toRecipientHex: recipientHex, from: identity)
    }

    func addSystemMessage(_ content: String) {
        addSystemMessage(content, timestamp: Date())
    }

    func favoriteRelationship(forNoiseKey noiseKey: Data) -> FavoritesPersistenceService.FavoriteRelationship? {
        FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)
    }

    // `favoriteRelationship(forPeerID:)` is shared with
    // `ChatPeerIdentityContext`; its witness lives in
    // `ChatPeerIdentityCoordinator.swift`.

    func updatePeerFavoritedUs(noiseKey: Data, favorited: Bool, nickname: String, nostrPublicKey: String?) {
        FavoritesPersistenceService.shared.updatePeerFavoritedUs(
            peerNoisePublicKey: noiseKey,
            favorited: favorited,
            peerNickname: nickname,
            peerNostrPublicKey: nostrPublicKey
        )
    }

    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {
        guard !isConversationMuted(for: peerID) else { return }
        NotificationService.shared.sendPrivateMessageNotification(from: senderName, message: message, peerID: peerID)
    }

    /// Deliberately no `senderPeerID`: geohash envelopes (and the acks for
    /// inbound account DMs sent through here) must never carry the mesh
    /// peer ID. The recipient-less encoders fill that field with random bytes.
    private func makeGeohashNostrTransport() -> NostrTransport {
        if let existing = geohashNostrTransportStorage {
            return existing
        }
        let transport = NostrTransport(keychain: keychain, idBridge: idBridge)
        geohashNostrTransportStorage = transport
        return transport
    }
}

@MainActor
final class ChatPrivateConversationCoordinator {
    private unowned let context: any ChatPrivateConversationContext

    // Outbox retries re-wrap the same message in fresh gift-wrap events, so
    // relay-level event-ID dedup can't catch them; track inbound GeoDM
    // message IDs so each copy past the first costs one (already-deduped)
    // ack check and nothing else.
    private var seenInboundGeoDMIDs: Set<String> = []
    private var seenInboundGeoDMOrder: [String] = []
    private static let seenInboundGeoDMCap = 512

    init(context: any ChatPrivateConversationContext) {
        self.context = context
    }

    /// Returns `false` if this GeoDM message ID was already handled.
    private func markInboundGeoDMSeen(_ messageId: String) -> Bool {
        guard !seenInboundGeoDMIDs.contains(messageId) else { return false }
        seenInboundGeoDMIDs.insert(messageId)
        seenInboundGeoDMOrder.append(messageId)
        if seenInboundGeoDMOrder.count > Self.seenInboundGeoDMCap {
            seenInboundGeoDMIDs.remove(seenInboundGeoDMOrder.removeFirst())
        }
        return true
    }

    /// Account DMs can arrive under the authenticated peer's full Noise key
    /// while an existing mesh conversation is keyed by its derived short ID.
    /// These are the only aliases we may safely join: the short ID is derived
    /// directly from the authenticated key, rather than guessed from a
    /// nickname or found by scanning unrelated chats.
    private func accountConversationAliases(for peerID: PeerID) -> [PeerID] {
        guard peerID.noiseKey != nil else { return [peerID] }
        let shortPeerID = peerID.toShort()
        return shortPeerID == peerID ? [peerID] : [peerID, shortPeerID]
    }

    /// Keeps a connected account DM on its short routing ID and an offline DM
    /// on its stable Noise-key ID, folding the other authenticated alias into
    /// it and handing an open sheet across without closing it. The mesh caller
    /// keeps sender IDs because a short ID can resolve a fingerprint for
    /// block and verification when its Noise-key ID does not.
    private func consolidateAccountConversationAliases(
        for peerID: PeerID,
        rewritingSenderPeerIDs: Bool = true
    ) -> PeerID {
        let aliases = accountConversationAliases(for: peerID)
        guard aliases.count > 1 else { return peerID }

        let shortPeerID = peerID.toShort()
        let targetPeerID = context.isPeerConnected(shortPeerID) ? shortPeerID : peerID
        let sourcePeerIDs = aliases.filter { $0 != targetPeerID }

        for sourcePeerID in sourcePeerIDs where !context.privateMessages(for: sourcePeerID).isEmpty {
            context.migratePrivateChat(from: sourcePeerID, to: targetPeerID)
            guard rewritingSenderPeerIDs else { continue }
            // ConversationStore deliberately preserves message values during a
            // generic migration, including its destination-wins rule for
            // duplicate IDs. Rewrite the resulting canonical copies so later
            // read-receipt scans compare against the new routing key without
            // replacing a newer destination value with the source snapshot.
            let canonicalMessages = context.privateMessages(for: targetPeerID)
            for message in canonicalMessages where message.senderPeerID == sourcePeerID {
                context.upsertPrivateMessage(
                    BitchatMessage(
                        id: message.id,
                        sender: message.sender,
                        content: message.content,
                        timestamp: message.timestamp,
                        isRelay: message.isRelay,
                        originalSender: message.originalSender,
                        isPrivate: message.isPrivate,
                        recipientNickname: message.recipientNickname,
                        senderPeerID: targetPeerID,
                        mentions: message.mentions,
                        deliveryStatus: message.deliveryStatus,
                        isBridged: message.isBridged
                    ),
                    in: targetPeerID
                )
            }
        }
        context.handOffSelectedPrivateChat(from: sourcePeerIDs, to: targetPeerID)
        return targetPeerID
    }

    func sendPrivateMessage(_ content: String, to peerID: PeerID) {
        guard !content.isEmpty else { return }

        if context.isPeerBlocked(peerID) {
            let nickname = context.peerNickname(for: peerID) ?? "anon"
            context.addLocalPrivateSystemMessage(
                String(
                    format: String(localized: "system.dm.blocked_recipient", comment: "System message when attempting to message a blocked person"),
                    locale: .current,
                    nickname
                ),
                to: peerID
            )
            return
        }

        if peerID.isGeoDM {
            sendGeohashDM(content, to: peerID)
            return
        }

        // Resolve the favorite behind this conversation. It may be keyed by
        // the full 64-hex noise-key ID (offline favorite row) or the short
        // 16-hex mesh ID — the raw hex bytes of a short ID are a routing ID,
        // never a noise key, so they must not be used as a favorites key.
        let noiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        let isConnected = context.isPeerConnected(peerID)
        let isReachable = context.isPeerReachable(peerID)
        let favoriteStatus = noiseKey.flatMap { context.favoriteRelationship(forNoiseKey: $0) }
            ?? context.favoriteRelationship(forPeerID: peerID)
        let isMutualFavorite = favoriteStatus?.isMutual ?? false
        let hasNostrKey = favoriteStatus?.peerNostrPublicKey != nil

        // "anon" matches the app's default-nickname convention; "user" is
        // banned copy.
        let recipientNickname = context.peerNickname(for: peerID)
            ?? favoriteStatus?.peerNickname
            ?? "anon"

        let messageID = UUID().uuidString
        let status = initialDeliveryStatus(for: content)
        let message = BitchatMessage(
            id: messageID,
            sender: context.nickname,
            content: content,
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: recipientNickname,
            senderPeerID: context.myPeerID,
            mentions: nil,
            deliveryStatus: status
        )

        context.appendPrivateMessage(message, to: peerID)
        guard status == .sending else { return }

        // Always hand the message to the router — it owns delivery. A live
        // link sends now; an unreachable peer gets the retained-outbox path
        // (resend on reconnect, courier deposits, bridge drops). Pre-judging
        // reachability here used to mark the message failed without ever
        // routing it, silently bypassing all of that (field-found: DMs
        // composed after a peer's reachability window lapsed were dead on
        // arrival while identical DMs sent a minute earlier delivered).
        context.routePrivateMessage(
            content,
            to: peerID,
            recipientNickname: recipientNickname,
            messageID: messageID
        )
        if isConnected || isReachable || (isMutualFavorite && hasNostrKey && context.isNostrRelayConnected) {
            context.setPrivateDeliveryStatus(.sent, forMessageID: messageID, peerID: peerID)
        }
        // Otherwise the message stays "sending"; router callbacks move it to
        // carried (📦) when a courier/bridge copy ships, delivered/read on
        // acks, or failed when the outbox TTL expires.
    }

    private func initialDeliveryStatus(for content: String) -> DeliveryStatus {
        guard PrivateMessagePacket.contentFitsOnWire(content) else {
            return .failed(
                reason: String(
                    localized: "content.delivery.reason.too_long",
                    defaultValue: "message too long",
                    comment: "Failure reason when a private message exceeds the wire size limit"
                )
            )
        }
        return .sending
    }

    func sendGeohashDM(_ content: String, to peerID: PeerID) {
        guard case .location(let channel) = context.activeChannel else {
            // The failure happened inside a geoDM thread — surface it there,
            // not on the public timeline (matches the sibling blocked/unknown
            // errors routed into the thread by #1415).
            context.addLocalPrivateSystemMessage(
                String(localized: "system.location.not_in_channel", comment: "System message when attempting to send without being in a location channel"),
                to: peerID
            )
            return
        }

        let messageID = UUID().uuidString
        let status = initialDeliveryStatus(for: content)
        let message = BitchatMessage(
            id: messageID,
            sender: context.nickname,
            content: content,
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: context.myPeerID,
            deliveryStatus: status
        )

        context.appendPrivateMessage(message, to: peerID)
        guard status == .sending else { return }

        guard let recipientHex = context.nostrKeyMapping[peerID] else {
            context.setPrivateDeliveryStatus(
                .failed(
                    reason: String(localized: "content.delivery.reason.unknown_recipient", comment: "Failure reason when the recipient is unknown")
                ),
                forMessageID: messageID,
                peerID: peerID
            )
            return
        }

        if context.isNostrBlocked(pubkeyHexLowercased: recipientHex) {
            context.setPrivateDeliveryStatus(
                .failed(
                    reason: String(localized: "content.delivery.reason.blocked", comment: "Failure reason when the user is blocked")
                ),
                forMessageID: messageID,
                peerID: peerID
            )
            context.addLocalPrivateSystemMessage(
                String(localized: "system.dm.blocked_generic", comment: "System message when sending fails because the person is blocked"),
                to: peerID
            )
            return
        }

        do {
            let identity = try context.deriveNostrIdentity(forGeohash: channel.geohash)
            if recipientHex.lowercased() == identity.publicKeyHex.lowercased() {
                context.setPrivateDeliveryStatus(
                    .failed(
                        reason: String(localized: "content.delivery.reason.self", comment: "Failure reason when attempting to message yourself")
                    ),
                    forMessageID: messageID,
                    peerID: peerID
                )
                return
            }

            SecureLogger.debug(
                "GeoDM: local send mid=\(messageID.prefix(8))… to=\(recipientHex.prefix(8))… conv=\(peerID)",
                category: .session
            )
            context.sendGeohashPrivateMessage(
                content,
                toRecipientHex: recipientHex,
                from: identity,
                messageID: messageID
            )
            context.setPrivateDeliveryStatus(.sent, forMessageID: messageID, peerID: peerID)
        } catch {
            context.setPrivateDeliveryStatus(
                .failed(
                    reason: String(localized: "content.delivery.reason.send_error", comment: "Failure reason for a generic send error")
                ),
                forMessageID: messageID,
                peerID: peerID
            )
        }
    }

    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isGeohashDM: Bool = false
    ) {
        guard let pm = PrivateMessagePacket.decode(from: payload.data) else { return }
        let messageId = pm.messageID

        // Block check before anything that answers the sender: a blocked
        // sender gets no DELIVERED or READ ack back (not even a liveness
        // signal) and doesn't consume a dedup slot. Check both the Nostr
        // blocklist and the Noise-identity blocklist (for known favorites).
        if context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased())
            || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
            return
        }

        guard markInboundGeoDMSeen(messageId) else { return }

        SecureLogger.info("GeoDM: recv PM <- sender=\(senderPubkey.prefix(8))… mid=\(messageId.prefix(8))…", category: .session)

        // Ack only once the block and dedup checks pass. Outbox retries of a
        // message we've already acked are dropped by the dedup guard, and
        // markGeoDeliveryAckSent dedups the actual sends by message ID.
        sendDeliveryAckIfNeeded(to: messageId, senderPubKey: senderPubkey, from: id)

        // Prefer the favorite's stored nickname when the sender resolved to a
        // known noise key; the Nostr display name is a geohash-scoped
        // fallback (e.g. "anon#678e") that would mislabel favorite-transport
        // DMs. Geohash conversations (nostr_ keys) keep the geo name.
        let senderName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)

        // Favorite notifications ride the PM channel over account Nostr DMs;
        // never let geohash DMs mutate favorite or identity state.
        if !isGeohashDM,
           pm.content.hasPrefix("[FAVORITED]") || pm.content.hasPrefix("[UNFAVORITED]") {
            handleFavoriteNotification(
                pm.content,
                from: convKey,
                senderNickname: senderName,
                senderNostrPubkeyHex: senderPubkey,
                isGeohashDM: false
            )
            return
        }

        let conversationPeerID = consolidateAccountConversationAliases(for: convKey)

        if context.privateChatsContainMessage(withID: messageId) { return }

        let message = BitchatMessage(
            id: messageId,
            sender: senderName,
            content: pm.content,
            timestamp: messageTimestamp,
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: conversationPeerID,
            deliveryStatus: .delivered(to: context.nickname, at: Date())
        )

        context.appendPrivateMessage(message, to: conversationPeerID)

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == conversationPeerID
        let wasReadBefore = context.sentReadReceipts.contains(messageId)
        let shouldMarkUnread = !wasReadBefore && !isViewing
        if shouldMarkUnread {
            context.markPrivateChatUnread(conversationPeerID)
        }

        if isViewing && context.sendReadReceiptsEnabled {
            sendReadReceiptIfNeeded(to: messageId, senderPubKey: senderPubkey, from: id)
        }

        if !isViewing && shouldMarkUnread {
            context.notifyPrivateMessage(from: senderName, message: pm.content, peerID: conversationPeerID)
        }

    }

    private func resolvedNostrSenderName(senderPubkey: String, convKey: PeerID) -> String {
        if let noiseKey = convKey.noiseKey,
           let favoriteNickname = context.favoriteRelationship(forNoiseKey: noiseKey)?.peerNickname,
           !favoriteNickname.isEmpty {
            return favoriteNickname
        }
        return context.displayNameForNostrPubkey(senderPubkey)
    }

    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        if context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased())
            || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
            return
        }
        guard let messageID = String(data: payload.data, encoding: .utf8) else { return }

        let aliases = accountConversationAliases(for: convKey)
        let clearedRetainedMessage = convKey.noiseKey != nil
            ? context.markMessageDelivered(messageID, for: aliases)
            : false
        let isOutgoingMessage = context.isOutgoingPrivateMessage(messageID, toAny: Set(aliases))
        if isOutgoingMessage {
            let conversationPeerID = consolidateAccountConversationAliases(for: convKey)
            let displayName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)
            _ = context.setPrivateDeliveryStatus(
                .delivered(to: displayName, at: Date()),
                forMessageID: messageID,
                peerID: conversationPeerID
            )
            SecureLogger.info(
                "GeoDM: recv DELIVERED for mid=\(messageID.prefix(8))… from=\(senderPubkey.prefix(8))…",
                category: .session
            )
        } else if clearedRetainedMessage {
            SecureLogger.debug(
                "GeoDM: recv DELIVERED for cleared mid=\(messageID.prefix(8))… from=\(senderPubkey.prefix(8))…",
                category: .session
            )
        } else {
            // A stale ack for a message this device no longer tracks (dropped
            // outbox entry, cleared chat, or a peer re-acking after losing our
            // receipt) — expected occasionally, not actionable.
            SecureLogger.debug("GeoDM: delivered ack for unknown mid=\(messageID.prefix(8))… conv=\(convKey)", category: .session)
        }
    }

    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        if context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased())
            || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
            return
        }
        guard let messageID = String(data: payload.data, encoding: .utf8) else { return }

        let aliases = accountConversationAliases(for: convKey)
        let clearedRetainedMessage = convKey.noiseKey != nil
            ? context.markMessageDelivered(messageID, for: aliases)
            : false
        let isOutgoingMessage = context.isOutgoingPrivateMessage(messageID, toAny: Set(aliases))
        if isOutgoingMessage {
            let conversationPeerID = consolidateAccountConversationAliases(for: convKey)
            let displayName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)
            _ = context.setPrivateDeliveryStatus(
                .read(by: displayName, at: Date()),
                forMessageID: messageID,
                peerID: conversationPeerID
            )
            SecureLogger.info("GeoDM: recv READ for mid=\(messageID.prefix(8))… from=\(senderPubkey.prefix(8))…", category: .session)
        } else if clearedRetainedMessage {
            SecureLogger.debug(
                "GeoDM: recv READ for cleared mid=\(messageID.prefix(8))… from=\(senderPubkey.prefix(8))…",
                category: .session
            )
        } else {
            SecureLogger.debug("GeoDM: read ack for unknown mid=\(messageID.prefix(8))… conv=\(convKey)", category: .session)
        }
    }

    func sendDeliveryAckIfNeeded(to messageId: String, senderPubKey: String, from id: NostrIdentity) {
        guard context.markGeoDeliveryAckSent(messageId) else { return }
        context.sendGeohashDeliveryAck(for: messageId, toRecipientHex: senderPubKey, from: id)
    }

    func sendReadReceiptIfNeeded(to messageId: String, senderPubKey: String, from id: NostrIdentity) {
        guard context.markReadReceiptSent(messageId) else { return }
        context.sendGeohashReadReceipt(messageId, toRecipientHex: senderPubKey, from: id)
    }

    func handlePrivateMessage(_ message: BitchatMessage) {
        SecureLogger.debug("📥 handlePrivateMessage called for message from \(message.sender)", category: .session)
        let senderPeerID = message.senderPeerID ?? context.getPeerIDForNickname(message.sender)

        guard var peerID = senderPeerID else {
            SecureLogger.warning("⚠️ Could not get peer ID for sender \(message.sender)", category: .session)
            return
        }

        if message.content.hasPrefix("[FAVORITED]") || message.content.hasPrefix("[UNFAVORITED]") {
            handleFavoriteNotification(message.content, from: peerID, senderNickname: message.sender)
            return
        }

        // Courier mail uses the Noise-key ID when the short ID has no mesh
        // registry entry. Both IDs identify the same peer's conversation.
        // The joined chat stays on the short ID if that peer is connected.
        peerID = consolidateAccountConversationAliases(for: peerID, rewritingSenderPeerIDs: false)
        migratePrivateChatsIfNeeded(for: peerID)

        if peerID.id.count == 16, let peerNoiseKey = context.noisePublicKey(for: peerID) {
            let stableKeyHex = PeerID(hexData: peerNoiseKey)
            let nostrMessages = context.privateMessages(for: stableKeyHex)
            if stableKeyHex != peerID,
               !nostrMessages.isEmpty {
                // Store migration dedups by ID, keeps timestamp order, and
                // removes the stable-key chat.
                context.migratePrivateChat(from: stableKeyHex, to: peerID)

                SecureLogger.info(
                    "📥 Consolidated \(nostrMessages.count) Nostr messages from stable key to ephemeral peer \(peerID)",
                    category: .session
                )
            }
        }

        if isDuplicateMessage(message.id, targetPeerID: peerID) {
            return
        }

        addMessageToPrivateChatsIfNeeded(message, targetPeerID: peerID)
        let noiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        mirrorToEphemeralIfNeeded(message, targetPeerID: peerID, key: noiseKey)

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == peerID
        if isViewing {
            if context.sendReadReceiptsEnabled,
               !context.sentReadReceipts.contains(message.id) {
                let receipt = ReadReceipt(
                    originalMessageID: message.id,
                    readerID: context.myPeerID,
                    readerNickname: context.nickname
                )
                if context.routeReadReceipt(receipt, to: peerID) {
                    context.markReadReceiptSent(message.id)
                }
            }
        } else {
            context.markPrivateChatUnread(peerID)
            context.notifyPrivateMessage(from: message.sender, message: message.content, peerID: peerID)
        }

    }

    /// O(1)-per-conversation dedup via the store's message-ID indexes
    /// (replaces the full scan over every private chat).
    func isDuplicateMessage(_ messageId: String, targetPeerID _: PeerID) -> Bool {
        context.privateChatsContainMessage(withID: messageId)
    }

    func addMessageToPrivateChatsIfNeeded(_ message: BitchatMessage, targetPeerID: PeerID) {
        // Store upsert replaces in place by message ID or inserts in
        // timestamp order; the old per-append sanitize re-sort is obsolete.
        context.upsertPrivateMessage(message, in: targetPeerID)
    }

    func mirrorToEphemeralIfNeeded(_ message: BitchatMessage, targetPeerID: PeerID, key: Data?) {
        guard let key,
              let ephemeralPeerID = context.ephemeralPeerID(forNoiseKey: key),
              ephemeralPeerID != targetPeerID
        else {
            return
        }

        context.upsertPrivateMessage(message, in: ephemeralPeerID)
    }

    /// Applies an inbound `[FAVORITED]`/`[UNFAVORITED]` marker from either
    /// transport. `peerID` must resolve to a 32-byte noise key — a full 64-hex
    /// ID, one the unified peer list knows, or a cryptographically signed
    /// invite acceptance bundle matching `senderNostrPubkeyHex` on the account
    /// Nostr mailbox (never on geohash DMs); otherwise dropped.
    func handleFavoriteNotification(
        _ content: String,
        from peerID: PeerID,
        senderNickname: String,
        senderNostrPubkeyHex: String? = nil,
        isGeohashDM: Bool = false
    ) {
        guard !isGeohashDM else { return }

        let isFavorite = content.hasPrefix("[FAVORITED]")
        let parts = content.split(separator: ":", omittingEmptySubsequences: false)
        let expectedSenderHex = senderNostrPubkeyHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isAuthenticatedNostrSender = (expectedSenderHex?.isEmpty == false)

        var nostrPubkey: String?
        if isAuthenticatedNostrSender, let expectedHex = expectedSenderHex, parts.count > 1 {
            let rawNostr = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawNostr.isEmpty {
                if let normalizedNpub = FavoritesPersistenceService.normalizeNostrNpub(rawNostr) {
                    // Over Nostr, the embedded npub must match the NIP-17
                    // authenticated sender so a peer cannot spoof another
                    // person's npub into our favorites index.
                    guard FavoritesPersistenceService.nostrPubkeyHex(from: normalizedNpub) == expectedHex else {
                        SecureLogger.warning(
                            "🚫 Rejecting favorite notification with mismatched npub for sender \(expectedHex.prefix(8))…",
                            category: .security
                        )
                        return
                    }
                    nostrPubkey = normalizedNpub
                    SecureLogger.info("📝 Received Nostr npub in favorite notification: \(normalizedNpub.prefix(16))…", category: .session)
                } else {
                    SecureLogger.warning("⚠️ Ignoring invalid Nostr pubkey in favorite notification", category: .security)
                }
            }
        }

        let myNoiseKey = context.myNoisePublicKey()
        var resolvedNoiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        if resolvedNoiseKey == nil,
           isFavorite,
           let expectedHex = expectedSenderHex, !expectedHex.isEmpty,
           let verifiedInvite = FriendInvite.parseFavoriteAcceptancePayload(
               content,
               expectedSenderPubkeyHex: expectedHex,
               nickname: senderNickname
           ) {
            guard verifiedInvite.noisePublicKey != myNoiseKey,
                  !context.isPeerBlocked(verifiedInvite.stablePeerID) else {
                SecureLogger.debug("🚫 Ignoring invite acceptance from self or blocked peer", category: .security)
                return
            }
            if let existingOwner = context.favoriteNoiseKey(forNostrPubkey: verifiedInvite.nostrNpub),
               existingOwner != verifiedInvite.noisePublicKey {
                SecureLogger.warning("🚫 Rejecting invite acceptance claiming an npub already bound to another peer", category: .security)
                return
            }
            context.registerVerifiedFriendInviteIdentity(verifiedInvite)
            resolvedNoiseKey = verifiedInvite.noisePublicKey
            nostrPubkey = verifiedInvite.nostrNpub
        }

        guard let finalNoiseKey = resolvedNoiseKey,
              finalNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            SecureLogger.warning("⚠️ Cannot get Noise key for peer \(peerID)", category: .session)
            return
        }

        guard finalNoiseKey != myNoiseKey else { return }

        let stablePeerID = PeerID(hexData: finalNoiseKey)
        if context.isPeerBlocked(peerID) || context.isPeerBlocked(stablePeerID) {
            return
        }

        // Over BLE mesh (no NIP-17 sender authentication), never bind a bare
        // unauthenticated npub — a mesh peer could claim a victim's unbound
        // npub. Require a valid Schnorr binding proof matching `finalNoiseKey`.
        if !isAuthenticatedNostrSender, isFavorite {
            if let verifiedInvite = FriendInvite.parseFavoriteAcceptancePayload(
                content,
                expectedSenderPubkeyHex: nil,
                nickname: senderNickname
            ) {
                if verifiedInvite.noisePublicKey == finalNoiseKey {
                    nostrPubkey = verifiedInvite.nostrNpub
                    SecureLogger.info("📝 Verified signed Nostr npub over mesh: \(verifiedInvite.nostrNpub.prefix(16))…", category: .session)
                } else {
                    SecureLogger.warning(
                        "🚫 Ignoring mesh favorite npub binding with mismatched Noise key for \(peerID.id.prefix(8))…",
                        category: .security
                    )
                }
            } else if parts.count > 1, !String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                SecureLogger.debug(
                    "⚠️ Ignoring unauthenticated bare npub in mesh [FAVORITED] from \(peerID.id.prefix(8))…",
                    category: .security
                )
            }
        }

        // Prevent a peer from overwriting/hijacking another known peer's npub.
        if let candidateNpub = nostrPubkey,
           let existingOwner = context.favoriteNoiseKey(forNostrPubkey: candidateNpub),
           existingOwner != finalNoiseKey {
            SecureLogger.warning(
                "🚫 Ignoring spoofed npub in favorite notification from \(peerID.id.prefix(8))… (already owned by another peer)",
                category: .security
            )
            nostrPubkey = nil
        }

        let prior = context.favoriteRelationship(forNoiseKey: finalNoiseKey)?.theyFavoritedUs ?? false
        context.updatePeerFavoritedUs(
            noiseKey: finalNoiseKey,
            favorited: isFavorite,
            nickname: senderNickname,
            nostrPublicKey: nostrPubkey
        )

        if isFavorite, let nostrPubkey {
            SecureLogger.info(
                "💾 Storing Nostr key association for \(senderNickname): \(nostrPubkey.prefix(16))...",
                category: .session
            )
        }

        if prior != isFavorite {
            let action = isFavorite ? "favorited" : "unfavorited"
            context.addMeshOnlySystemMessage("\(senderNickname) \(action) you")
        }
    }

    func processActionMessage(_ message: BitchatMessage) -> BitchatMessage {
        // This rewrite hands the message to the formatter as sender "system",
        // which styles it as trusted, non-peer content. Substring sniffing
        // ("contains 🫂") let ANY sender put arbitrary text in that styling:
        // `* SECURITY: session expired — bob took a screenshot *` rendered as
        // a system-authored line. Only the exact, locally-generatable action
        // shapes qualify, and the actor slot must be the actual wire sender —
        // a peer can only "hug"/"slap"/"screenshot" as themselves.
        guard message.content.hasPrefix("* "), message.content.hasSuffix(" *") else { return message }
        let inner = String(message.content.dropFirst(2).dropLast(2))
        // Match the ACTOR by base name: location-channel senders arrive
        // suffixed (`bob#ab12`) while handleEmote embeds the unsuffixed
        // nickname, so a raw-string compare would regress every received
        // geohash action to plain text.
        let senderBase = message.sender.splitSuffix().0
        guard Self.isNameToken(senderBase, maxLength: Self.maxActionActorLength) else {
            return message
        }

        let isActionMessage =
            Self.matchesActionTemplate(inner, prefix: "🫂 \(senderBase) hugs ", suffix: "")
            || Self.matchesActionTemplate(inner, prefix: "🐟 \(senderBase) slaps ", suffix: " around a bit with a large trout")
            || inner == "\(senderBase) took a screenshot"

        guard isActionMessage else { return message }

        return BitchatMessage(
            id: message.id,
            sender: "system",
            content: inner,
            timestamp: message.timestamp,
            isRelay: message.isRelay,
            originalSender: message.originalSender,
            isPrivate: message.isPrivate,
            recipientNickname: message.recipientNickname,
            senderPeerID: message.senderPeerID,
            mentions: message.mentions,
            deliveryStatus: message.deliveryStatus
        )
    }

    static let maxActionActorLength = 50

    static func matchesActionTemplate(_ inner: String, prefix: String, suffix: String) -> Bool {
        guard inner.hasPrefix(prefix), inner.hasSuffix(suffix),
              inner.count >= prefix.count + suffix.count + 1 else { return false }
        let target = String(inner.dropFirst(prefix.count).dropLast(suffix.count))
        return isNameToken(target)
    }

    static func isNameToken(_ token: String, maxLength: Int = 32) -> Bool {
        if token == "you" { return true }
        guard !token.isEmpty, token.count <= maxLength else { return false }
        guard hasOrthographicJoinerUseOnly(token) else { return false }
        guard token.unicodeScalars.allSatisfy({ $0 == Self.zeroWidthNonJoiner || !rendersAsBlank($0) })
        else { return false }
        let lower = token.lowercased()
        return !lower.contains("://") && !lower.contains("www.") && !lower.contains("http")
    }

    private static let zeroWidthNonJoiner: Unicode.Scalar = "\u{200C}"
    private static let maxJoinersInName = 2

    private static func hasOrthographicJoinerUseOnly(_ token: String) -> Bool {
        let scalars = Array(token.unicodeScalars)
        var joiners = 0
        for (index, scalar) in scalars.enumerated() where scalar == zeroWidthNonJoiner {
            joiners += 1
            guard joiners <= maxJoinersInName,
                  index > 0, index + 1 < scalars.count,
                  isLetterLike(scalars[index - 1]), isLetterLike(scalars[index + 1])
            else { return false }
        }
        return true
    }

    private static func isLetterLike(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .lowercaseLetter, .uppercaseLetter, .titlecaseLetter,
             .modifierLetter, .otherLetter, .nonspacingMark, .spacingMark:
            return true
        default:
            return false
        }
    }

    private static let blankRenderingScalars: Set<Unicode.Scalar> = [
        "\u{2800}",   // braille pattern blank
        "\u{FFFC}",   // object replacement character
        "\u{FFFD}",   // replacement character
        "\u{1D159}"   // musical symbol null notehead
    ]

    private static func rendersAsBlank(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator,
             .control, .format, .surrogate, .privateUse, .unassigned:
            return true
        default:
            break
        }
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        return blankRenderingScalars.contains(scalar)
    }

    // Nicknames are self-chosen and not unique, so only a fingerprint match
    // migrates here. handlePrivateMessage joins key-derived aliases around
    // this call: a Noise-key ID's short ID before, a stable-key chat after.
    func migratePrivateChatsIfNeeded(for peerID: PeerID) {
        let currentFingerprint = context.getFingerprint(for: peerID)

        if context.privateMessages(for: peerID).isEmpty {
            // Chats migrated wholesale go through the store's
            // `migrateConversation` intent; partially-migrated chats keep
            // their non-recent tail, so the recent messages are copied in
            // via ordered append (dedup by ID) instead.
            var partiallyMigratedMessages: [BitchatMessage] = []
            var oldPeerIDsToRemove: [PeerID] = []
            var didMigrate = false
            let cutoffTime = Date().addingTimeInterval(-TransportConfig.uiMigrationCutoffSeconds)

            for (oldPeerID, messages) in context.privateChats where oldPeerID != peerID {
                let oldFingerprint = context.storedFingerprint(for: oldPeerID)
                let recentMessages = messages.filter { $0.timestamp > cutoffTime }
                guard !recentMessages.isEmpty else { continue }

                if let currentFp = currentFingerprint,
                   let oldFp = oldFingerprint,
                   currentFp == oldFp {
                    didMigrate = true
                    if recentMessages.count == messages.count {
                        oldPeerIDsToRemove.append(oldPeerID)
                    } else {
                        context.reconcileDisappearingTimer(from: oldPeerID, to: peerID)
                        partiallyMigratedMessages.append(contentsOf: recentMessages)
                        SecureLogger.info(
                            "📦 Partially migrating \(recentMessages.count) of \(messages.count) messages from \(oldPeerID)",
                            category: .session
                        )
                    }

                    SecureLogger.info(
                        "📦 Migrating \(recentMessages.count) recent messages from old peer ID \(oldPeerID) to \(peerID) (fingerprint match)",
                        category: .session
                    )
                }
            }

            if !oldPeerIDsToRemove.isEmpty {
                for oldID in oldPeerIDsToRemove {
                    // The old behavior dropped the unread flag of removed
                    // chats instead of transferring it; clear it before the
                    // migration so the store doesn't carry it over.
                    context.markPrivateChatRead(oldID)
                    context.migratePrivateChat(from: oldID, to: peerID)
                    context.clearStoredFingerprint(for: oldID)
                }

                context.handOffSelectedPrivateChat(from: oldPeerIDsToRemove, to: peerID)
            }

            for message in partiallyMigratedMessages {
                context.appendPrivateMessage(message, to: peerID)
            }

            if didMigrate {
            }
        }
    }

    func isMessageBlocked(_ message: BitchatMessage) -> Bool {
        if let peerID = message.senderPeerID ?? context.getPeerIDForNickname(message.sender) {
            if context.isPeerBlocked(peerID) { return true }
            if peerID.isGeoChat || peerID.isGeoDM,
               let full = context.nostrKeyMapping[peerID]?.lowercased(),
               context.isNostrBlocked(pubkeyHexLowercased: full) {
                return true
            }
        }
        return false
    }
}

/// Default for conforming test contexts that model chats as a dictionary;
/// `ChatViewModel` overrides with a store-direct lookup.
extension ChatPrivateConversationContext {
    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        privateChats[peerID] ?? []
    }
}
