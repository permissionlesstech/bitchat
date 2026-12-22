import BitFoundation
import BitLogger
import Foundation

/// One inbound Nostr DM as one local identity received it. The account key
/// and each location key keep their own dedup and DELIVERED records, so a
/// message ID sent to two identities never shows that one person owns both.
struct NostrInboundDMKey: Hashable {
    let messageID: String
    // periphery:ignore - read only via the synthesized Hashable (set-key identity)
    let recipientPubkeyHex: String

    init(messageID: String, recipientPubkeyHex: String) {
        self.messageID = messageID
        self.recipientPubkeyHex = recipientPubkeyHex.lowercased()
    }
}

/// The narrow surface `ChatPrivateConversationCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// async relay callbacks can never trap on owner teardown (see
/// `ChatPrivateConversationCoordinatorContextTests`). The surface is intentionally large — it
/// documents the coordinator's real coupling to private-chat state, peer
/// identity, and the routing/ack transports.
@MainActor
protocol ChatPrivateConversationContext: ChatIdentityContext, ChatDirectMessageStoreContext, ChatAccountConversationMigrationContext {
    // MARK: Conversation state
    var privateChats: [PeerID: [BitchatMessage]] { get }
    var selectedPrivateChatPeer: PeerID? { get }
    /// Whether the app is currently active in the foreground. A DM left open
    /// while the app is backgrounded or the phone is locked must not emit
    /// instant read receipts or suppress notifications.
    var isAppActive: Bool { get }
    /// Whether the user's current privacy posture allows emitting read receipts.
    var sendReadReceiptsEnabled: Bool { get }
    var nostrKeyMapping: [PeerID: String] { get }

    // MARK: Conversation store intents
    /// Applies a delivery status by message ID; returns `false` when the
    /// message is unknown or the update would downgrade the status.
    @discardableResult
    func setPrivateDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, peerID: PeerID) -> Bool
    func markPrivateChatUnread(_ peerID: PeerID)
    func markPrivateChatUnread(_ peerID: PeerID, firstUnreadMessageID: String?)
    /// Reconciles the destination peer ID's disappearing timer with the source
    /// without removing the source (partial migrations).
    func reconcileDisappearingTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID)
    /// Stores a cryptographically verified identity bundle received in a remote
    /// `[FAVORITED]` invite acceptance notification.
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite)
    /// `true` when the private chat of one of `peerIDs` contains `messageID`.
    func privateChatsContainMessage(withID messageID: String, inAnyOf peerIDs: [PeerID]) -> Bool
    /// `true` when `messageID` or its peer/pubkey was explicitly deleted by the user
    /// before/at `timestamp`, preventing Nostr 48h replay from resurrecting deleted chats.
    func isDeletedPrivateMessage(
        messageID: String,
        peerID: PeerID,
        senderPubkey: String?,
        timestamp: Date
    ) -> Bool
    /// `true` only when `messageID` is one of our outgoing messages in at least
    /// one of the authenticated peer's conversation aliases.
    func isOutgoingPrivateMessage(_ messageID: String, toAny peerIDs: Set<PeerID>) -> Bool

    /// Whether the read of `messageID` in `peerID`'s thread is handled (READ
    /// sent or withheld). Location and account Nostr threads keep their own
    /// records, so the same ID in another identity's thread is a separate read.
    func hasHandledRead(_ messageID: String, in peerID: PeerID) -> Bool
    /// Records that a READ for `messageID` in `peerID`'s thread is being sent.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @discardableResult
    func markReadReceiptSent(_ messageID: String, in peerID: PeerID) -> Bool
    /// Records the read of `messageID` in `peerID`'s thread as handled without
    /// a READ (receipts off). Returns `false` when the read was already recorded.
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String, in peerID: PeerID) -> Bool
    /// Records that the identity `identityPubkeyHex` is sending a Nostr
    /// DELIVERED ack for `messageID`. Returns `false` when that identity
    /// already recorded one — the caller must skip sending.
    @discardableResult
    func markGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool
    func hasSentGeoDeliveryAck(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool
    /// Removes a previously recorded DELIVERED ACK marker when NIP-01 `OK`
    /// fails so the ACK can be retried cleanly on reconnect/backoff.
    func unmarkGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String)
    /// True while persisted private history has not finished restoring yet
    /// (cold launch or locked-screen wake), so authenticated receipts for
    /// unknown message IDs are buffered and replayed once history loads.
    var shouldBufferUnmatchedDeliveryReceipt: Bool { get }
    func bufferPendingDeliveryReceipt(
        messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>,
        senderPubkey: String?,
        isAccountScoped: Bool
    )
    /// Records that `messageID` was pre-inserted via NSE push handoff and still
    /// owes its initial Nostr `DELIVERED` ACK once live relay replay arrives.
    func recordPendingPushHandoffAck(_ messageID: String)
    func hasPendingPushHandoffAck(_ messageID: String) -> Bool
    /// Consumes a pending push-handoff ACK flag for `messageID`, returning `true`
    /// when a live `DELIVERED` ACK is still owed.
    @discardableResult
    func consumePendingPushHandoffAck(_ messageID: String) -> Bool
    /// Moves the open private chat to `newPeerID` when the current selection is
    /// one of the peer IDs being migrated away.
    func handOffSelectedPrivateChat(from oldPeerIDs: [PeerID], to newPeerID: PeerID)

    // MARK: Peers & identity
    func peerNickname(for peerID: PeerID) -> String?
    func isPeerConnected(_ peerID: PeerID) -> Bool
    func isPeerReachable(_ peerID: PeerID) -> Bool
    func confirmsMeshSendImmediately(to peerID: PeerID) -> Bool
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func noisePublicKey(for peerID: PeerID) -> Data?
    /// Resolves a short conversation ID when its live mesh identity is gone.
    func offlineStablePeerID(for shortPeerID: PeerID) -> PeerID?
    func getFingerprint(for peerID: PeerID) -> String?
    func storedFingerprint(for peerID: PeerID) -> String?
    func clearStoredFingerprint(for peerID: PeerID)

    // MARK: Nostr identity
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity
    func currentNostrIdentity() -> NostrIdentity?
    /// Originating geohash bound to a GeoDM conversation, if recorded.
    func geohashForGeoDM(_ peerID: PeerID) -> String?
    /// Whether at least one default (DM-capable) Nostr relay is connected right
    /// now. Prevents offline mutual-favorite DMs from falsely showing `.sent`
    /// while they are actually queued in the outbox waiting for internet.
    var isNostrRelayConnected: Bool { get }
    /// Whether panic-recovery and Nostr activation policy currently permit
    /// outbound Nostr traffic (including GeoDM / account-DM acks and receipts).
    var isNostrOutboundAllowed: Bool { get }
    /// True when the transport stack confirms Nostr 1:1 DM sends asynchronously
    /// via NIP-01 `OK` (`MessageRouter.onMessageSent`) instead of stamping
    /// `.sent` synchronously before any relay accepts the event.
    var usesConfirmedNostrPrivateSend: Bool { get }

    // MARK: Routing & acknowledgements
    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String)
    /// Confirms an authenticated delivery/read acknowledgement so the router
    /// stops retaining the original private message for resend. The peer
    /// aliases scope the removal to the authenticated sender.
    @discardableResult
    func markMessageDelivered(_ messageID: String, for peerIDs: [PeerID]) -> Bool
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool
    func sendGeohashPrivateMessage(_ content: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, messageID: String)
    func sendGeohashPrivateMessageConfirmed(
        _ content: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        messageID: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    )
    func sendGeohashDeliveryAck(for messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity)
    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity)
    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, in peerID: PeerID)
    func sendNostrDeliveryAck(
        for messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        isGeohashDM: Bool
    )
    func sendNostrReadReceipt(
        _ messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        in peerID: PeerID,
        isGeohashDM: Bool
    )
    /// Sends a signed Nostr route binding payload over the Noise session.
    func sendNostrRouteExchangePayload(_ payload: Data, to peerID: PeerID)
    /// Persists a verified mutual-DM Nostr route and refreshes transport routing.
    /// Pass `authenticatedOverNoise: true` only when the binding arrived over a
    /// Noise session for `noiseKey`; only then may it replace a different npub.
    func storeNostrPeerRoute(noiseKey: Data, nostrPubkey: String, nickname: String, authenticatedOverNoise: Bool)
    /// True when this device already stores a verified Nostr route for `noiseKey`.
    func hasStoredNostrPeerRoute(forNoiseKey noiseKey: Data) -> Bool
    /// True when this device stores a Nostr pubkey for `noiseKey` (favorite,
    /// Nostr route or verified group binding) that differs from `nostrPubkey`.
    func storedNostrPubkeyDiffers(forNoiseKey noiseKey: Data, from nostrPubkey: String) -> Bool
    /// Validates whether an unauthenticated-for-Noise Nostr invite/acceptance
    /// may bind `(noiseKey, signingKey)` to `nostrNpub` without hijacking an
    /// already-known BLE contact or pinned identity.
    func canBindNostrIdentityFromUnauthenticatedChannel(
        noiseKey: Data,
        signingKey: Data,
        nostrNpub: String,
        hasVerifiedEd25519Binding: Bool
    ) -> Bool
    /// True once the stores behind `storedNostrPubkeyDiffers` finished their first load.
    var nostrBindingStoresLoaded: Bool { get }
    /// Waits for that first load; `false` when a store stays unreadable.
    func waitForNostrBindingStores() async -> Bool
    /// Known nickname from a learned mutual-DM route or shared group, if any.
    func hybridSenderNickname(for peerID: PeerID, noiseKey: Data?) -> String?
    /// True when `peerID` has any 1:1 Nostr route (favorite, mutual DM, or shared group).
    func hasDirectNostrRoute(for peerID: PeerID) -> Bool

    // MARK: System messages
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
    /// Account `nostr_` threads whose mapped Nostr pubkey is bound to `noiseKey`
    /// via a favorite or learned mutual-DM route. Default implementation scans
    /// `nostrKeyMapping`; `ChatViewModel` resolves in O(1) via reverse indexes.
    func boundAccountNostrThreads(forNoiseKey noiseKey: Data) -> [PeerID]
    /// Our own 32-byte Noise static public key (used to reject self-favorites).
    func myNoisePublicKey() -> Data
    /// Our own 32-byte Ed25519 signing public key (used to sign mutual-DM Nostr route bindings).
    func mySigningPublicKey() -> Data
    /// Signs `data` with our Ed25519 mesh signing key (used to co-sign bidirectional invite bindings).
    func noiseSignData(_ data: Data) -> Data?
    /// Registers an accepted/verified invite identity; `pinSigningKey` should be
    /// false for unsolicited Nostr bundles lacking an Ed25519 co-signature.
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite, pinSigningKey: Bool)
    /// Persists that the peer favorited/unfavorited us (favorites store write).
    func updatePeerFavoritedUs(noiseKey: Data, favorited: Bool, nickname: String, nostrPublicKey: String?)
    /// Posts the incoming-private-message local notification.
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID)
    /// True when Stealth Mode is active (suppresses Nostr route exchange and persistence).
    var isStealthMode: Bool { get }
    /// Catch-up aware private-message notification (coalesces older reconnect/courier arrivals).
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID, isCatchUp: Bool)
    /// Absorbs a finalized remote voice-note descriptor into an already-streamed
    /// live voice bubble for the same burst, avoiding duplicate rows.
    func absorbFinalizedPrivateVoiceNote(_ message: BitchatMessage) -> Bool
}

extension ChatPrivateConversationContext {
    func markPrivateChatUnread(_ peerID: PeerID, firstUnreadMessageID: String?) {
        markPrivateChatUnread(peerID)
    }
    func hasSentGeoDeliveryAck(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool { false }
    func unmarkGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) {}
    var shouldBufferUnmatchedDeliveryReceipt: Bool { false }
    func bufferPendingDeliveryReceipt(
        messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>,
        senderPubkey: String?,
        isAccountScoped: Bool
    ) {}
    func sendGeohashReadReceipt(
        _ messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        in _: PeerID
    ) {
        sendGeohashReadReceipt(messageID, toRecipientHex: recipientHex, from: identity)
    }
    func recordPendingPushHandoffAck(_ messageID: String) {}
    func hasPendingPushHandoffAck(_ messageID: String) -> Bool { false }
    @discardableResult
    func consumePendingPushHandoffAck(_ messageID: String) -> Bool { false }
    func boundAccountNostrThreads(forNoiseKey noiseKey: Data) -> [PeerID] {
        nostrKeyMapping.compactMap { thread, pubkey in
            guard thread.isGeoDM,
                  geohashForGeoDM(thread) == nil,
                  favoriteNoiseKey(forNostrPubkey: pubkey) == noiseKey else { return nil }
            return thread
        }
    }
    func absorbFinalizedPrivateVoiceNote(_ message: BitchatMessage) -> Bool { false }
    func offlineStablePeerID(for shortPeerID: PeerID) -> PeerID? { nil }
    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID, isCatchUp: Bool) {
        notifyPrivateMessage(from: senderName, message: message, peerID: peerID)
    }
    var usesConfirmedNostrPrivateSend: Bool { false }
    var isNostrOutboundAllowed: Bool { true }
    func confirmsMeshSendImmediately(to peerID: PeerID) -> Bool { false }
    func currentNostrIdentity() -> NostrIdentity? { nil }
    func geohashForGeoDM(_ peerID: PeerID) -> String? { nil }
    func reconcileDisappearingTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID) {}
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite) {
        registerVerifiedFriendInviteIdentity(invite, pinSigningKey: true)
    }
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite, pinSigningKey: Bool) {}
    func mySigningPublicKey() -> Data { Data() }
    func noiseSignData(_ data: Data) -> Data? { nil }
    func canBindNostrIdentityFromUnauthenticatedChannel(
        noiseKey: Data,
        signingKey: Data,
        nostrNpub: String,
        hasVerifiedEd25519Binding: Bool
    ) -> Bool {
        guard nostrBindingStoresLoaded else { return false }
        if let existingOwner = favoriteNoiseKey(forNostrPubkey: nostrNpub),
           existingOwner != noiseKey {
            return false
        }
        return !storedNostrPubkeyDiffers(forNoiseKey: noiseKey, from: nostrNpub)
    }
    func sendNostrRouteExchangePayload(_ payload: Data, to peerID: PeerID) {}
    func storeNostrPeerRoute(noiseKey: Data, nostrPubkey: String, nickname: String, authenticatedOverNoise: Bool) {}
    func hasStoredNostrPeerRoute(forNoiseKey noiseKey: Data) -> Bool { false }
    func hybridSenderNickname(for peerID: PeerID, noiseKey: Data?) -> String? { nil }
    func hasDirectNostrRoute(for peerID: PeerID) -> Bool { false }
    func isDeletedPrivateMessage(
        messageID: String,
        peerID: PeerID,
        senderPubkey: String?,
        timestamp: Date
    ) -> Bool { false }
    func sendGeohashPrivateMessageConfirmed(
        _ content: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        messageID: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        sendGeohashPrivateMessage(content, toRecipientHex: recipientHex, from: identity, messageID: messageID)
        completion(true)
    }
    func sendNostrDeliveryAck(
        for messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        isGeohashDM: Bool
    ) {
        sendGeohashDeliveryAck(for: messageID, toRecipientHex: recipientHex, from: identity)
    }
    func sendNostrReadReceipt(
        _ messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        in peerID: PeerID,
        isGeohashDM: Bool
    ) {
        sendGeohashReadReceipt(messageID, toRecipientHex: recipientHex, from: identity, in: peerID)
    }
}

extension ChatViewModel: ChatPrivateConversationContext {
    // `privateChats` and `notifyUIChanged()` are shared requirements with
    // `ChatDeliveryContext`; the single-writer intent ops (`hasHandledRead`,
    // `markReadReceiptSent`, `markReadReceiptWithheld`, `markGeoDeliveryAckSent`,
    // `handOffSelectedPrivateChat`) live next to their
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

    func confirmsMeshSendImmediately(to peerID: PeerID) -> Bool {
        meshService.confirmsPrivateSendImmediately(to: peerID)
    }

    func noisePublicKey(for peerID: PeerID) -> Data? {
        if let sessionKey = meshService.noiseSessionPublicKeyData(for: peerID.toShort()),
           sessionKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return sessionKey
        }
        if let unifiedKey = unifiedPeerService.getPeer(by: peerID)?.noisePublicKey,
           unifiedKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return unifiedKey
        }
        return peerID.noiseKey
    }

    func offlineStablePeerID(for shortPeerID: PeerID) -> PeerID? {
        privateChatManager.resolveStablePeerID?(shortPeerID)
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

    func absorbFinalizedPrivateVoiceNote(_ message: BitchatMessage) -> Bool {
        liveVoiceCoordinator.absorbFinalizedVoiceNote(message)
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
        isNostrDMRelayConnected()
            || (networkActivationAllowed
                && isNostrActivationAllowed()
                && geohashNostrTransportStorage?.hasConnectedDMRelay == true)
    }

    var isNostrOutboundAllowed: Bool {
        networkActivationAllowed && isNostrActivationAllowed()
    }

    var usesConfirmedNostrPrivateSend: Bool { true }

    func sendGeohashPrivateMessageConfirmed(
        _ content: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        messageID: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        makeGeohashNostrTransport().sendPrivateMessageGeohashConfirmed(
            content: content,
            toRecipientHex: recipientHex,
            from: identity,
            messageID: messageID,
            completion: completion
        )
    }

    func sendNostrRouteExchangePayload(_ payload: Data, to peerID: PeerID) {
        (meshService as? MeshGroupMessaging)?.sendNostrRouteExchange(payload, to: peerID)
    }

    func storeNostrPeerRoute(noiseKey: Data, nostrPubkey: String, nickname: String, authenticatedOverNoise: Bool) {
        if nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey,
            nostrPubkey: nostrPubkey,
            nickname: nickname,
            authenticatedOverNoise: authenticatedOverNoise
        ) {
            let stablePeerID = PeerID(hexData: noiseKey)
            if let accountPubkey = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey),
               nostrKeyMapping[PeerID(nostr_: accountPubkey)] != nil {
                privateConversationCoordinator.consolidateAccountConversationAliases(
                    for: stablePeerID, accountPubkey: accountPubkey
                )
            }
            syncDirectNostrRoutes()
        }
    }

    func hasStoredNostrPeerRoute(forNoiseKey noiseKey: Data) -> Bool {
        nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: noiseKey) != nil
    }

    func boundAccountNostrThreads(forNoiseKey noiseKey: Data) -> [PeerID] {
        var candidatePubkeys: [String] = []
        if let rawFavoritePubkey = FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)?.peerNostrPublicKey,
           let favHex = FavoritesPersistenceService.nostrPubkeyHex(from: rawFavoritePubkey) {
            candidatePubkeys.append(favHex)
        }
        if let routeHex = nostrPeerRouteStore.routes[noiseKey]?.nostrPubkeyHex.lowercased(),
           !candidatePubkeys.contains(routeHex) {
            candidatePubkeys.append(routeHex)
        }
        guard !candidatePubkeys.isEmpty else { return [] }
        var result: [PeerID] = []
        for pubkeyHex in candidatePubkeys {
            for thread in mappedPeerIDs(forNostrPubkeyHexLowercased: pubkeyHex) {
                guard thread.isGeoDM,
                      geoDMGeohashByPeerID[thread] == nil,
                      favoriteNoiseKey(forNostrPubkey: pubkeyHex) == noiseKey else { continue }
                result.append(thread)
            }
        }
        return result
    }

    func hybridSenderNickname(for peerID: PeerID, noiseKey: Data?) -> String? {
        if let noiseKey,
           let routeNick = nostrPeerRouteStore.nickname(forNoiseKey: noiseKey),
           !routeNick.isEmpty {
            return routeNick
        }
        if let meshNick = peerNickname(for: peerID), !meshNick.isEmpty {
            return meshNick
        }
        let short = peerID.toShort()
        let myFP = myNoiseFingerprint()
        for group in groupStore.groups {
            if let member = group.members.first(where: {
                $0.fingerprint != myFP && String($0.fingerprint.prefix(16)) == short.id
            }), !member.nickname.isEmpty {
                return member.nickname
            }
        }
        return nil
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

    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, in peerID: PeerID) {
        makeGeohashNostrTransport().sendReadReceiptGeohash(
            messageID,
            toRecipientHex: recipientHex,
            from: identity,
            threadPeerID: peerID
        )
    }

    func sendNostrDeliveryAck(
        for messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        isGeohashDM: Bool
    ) {
        if isGeohashDM {
            sendGeohashDeliveryAck(for: messageID, toRecipientHex: recipientHex, from: identity)
        } else {
            makeGeohashNostrTransport().sendAccountDeliveryAck(for: messageID, toRecipientHex: recipientHex, from: identity)
        }
    }

    func sendNostrReadReceipt(
        _ messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        in peerID: PeerID,
        isGeohashDM: Bool
    ) {
        if isGeohashDM {
            sendGeohashReadReceipt(messageID, toRecipientHex: recipientHex, from: identity, in: peerID)
        } else {
            makeGeohashNostrTransport().sendAccountReadReceipt(
                messageID,
                toRecipientHex: recipientHex,
                from: identity,
                threadPeerID: peerID
            )
        }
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
        notifyPrivateMessage(from: senderName, message: message, peerID: peerID, isCatchUp: false)
    }

    func isDeletedPrivateMessage(
        messageID: String,
        peerID: PeerID,
        senderPubkey: String?,
        timestamp: Date
    ) -> Bool {
        encryptedHistoryStore.isDeletedPrivateMessage(
            messageID: messageID,
            peerID: peerID,
            senderPubkey: senderPubkey,
            timestamp: timestamp
        )
    }

    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID, isCatchUp: Bool) {
        guard !isConversationMuted(for: peerID, in: userDefaults) else { return }
        let threadKey = canonicalMuteKey(for: peerID)
        notificationService.sendPrivateMessageNotification(
            from: senderName,
            message: message,
            peerID: peerID,
            threadKey: threadKey,
            isCatchUp: isCatchUp,
            forceRedact: !allowsEncryptedMediaDiskCache(for: peerID)
        )
    }

    /// Deliberately no `senderPeerID`: geohash envelopes (and the acks for
    /// inbound account DMs sent through here) must never carry the mesh
    /// peer ID. The recipient-less encoders fill that field with random bytes.
    private func makeGeohashNostrTransport() -> NostrTransport {
        if let existing = geohashNostrTransportStorage {
            return existing
        }
        let transport = NostrTransport(keychain: keychain, idBridge: idBridge)
        configureNostrAckCallbacks(on: transport)
        geohashNostrTransportStorage = transport
        return transport
    }
}

/// Default for conforming test contexts that model chats as a dictionary;
/// `ChatViewModel` overrides with a store-direct lookup.
extension ChatPrivateConversationContext {
    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        privateChats[peerID] ?? []
    }

    func privateChatsContainMessage(withID messageID: String, inAnyOf peerIDs: [PeerID]) -> Bool {
        peerIDs.contains { peerID in
            privateMessages(for: peerID).contains { $0.id == messageID }
        }
    }
}
