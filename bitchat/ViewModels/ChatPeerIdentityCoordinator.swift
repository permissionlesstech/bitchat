import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

/// The narrow surface `ChatPeerIdentityCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap (see
/// `ChatPeerIdentityCoordinatorContextTests`). Several members are flattened
/// service accesses —
/// this coordinator implements the `ChatViewModel`-level peer-identity API, so
/// its context members deliberately sit one level below those wrappers
/// (`unifiedIsBlocked(_:)` vs `isPeerBlocked(_:)`, `unifiedFingerprint(for:)`
/// vs `getFingerprint(for:)`, …) to avoid call cycles.
///
/// `privateMessages(for:)`, `appendPrivateMessage(_:to:)` and
/// `markPrivateChatRead(_:)` come from `ChatDirectMessageStoreContext`.
@MainActor
protocol ChatPeerIdentityContext: ChatDirectMessageStoreContext {
    // MARK: Conversation state
    var privateChats: [PeerID: [BitchatMessage]] { get }
    var unreadPrivateMessages: Set<PeerID> { get }
    /// Sets the peer's unread flag (shared requirement with the inbound DM
    /// paths; witness on `ChatViewModel`).
    func markPrivateChatUnread(_ peerID: PeerID)
    /// Moves all messages from `oldPeerID`'s chat into `newPeerID`'s chat
    /// (dedup by ID, order preserved, unread carried, old chat removed).
    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID)
    var selectedPrivateChatPeer: PeerID? { get set }
    var selectedPrivateChatFingerprint: String? { get set }
    var myPeerID: PeerID { get }
    var activeChannel: ChannelID { get }
    func addSystemMessage(_ content: String)

    // MARK: Private chat session lifecycle
    /// Merges history stored under the peer's known Noise key into `peerID`'s chat.
    /// Returns `true` when unread messages were discovered during consolidation.
    @discardableResult
    func consolidatePrivateMessages(for peerID: PeerID) -> Bool
    /// Re-targets the private chat session: selection mutates through the
    /// `ConversationStore` intent (the store owns selection).
    func beginPrivateChatSession(with peerID: PeerID)
    func markPrivateMessagesAsRead(from peerID: PeerID)

    // MARK: Unified peer service
    var connectedPeers: Set<PeerID> { get }
    /// The peer's current entry in the unified peer service, if known.
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer?
    func unifiedIsBlocked(_ peerID: PeerID) -> Bool
    func unifiedFingerprint(for peerID: PeerID) -> String?
    func unifiedPeerID(forNickname nickname: String) -> PeerID?

    // MARK: Mesh & Noise sessions
    func isPeerConnected(_ peerID: PeerID) -> Bool
    func isPeerReachable(_ peerID: PeerID) -> Bool
    func peerNickname(for peerID: PeerID) -> String?
    func meshPeerNicknames() -> [PeerID: String]
    func noiseSessionState(for peerID: PeerID) -> LazyHandshakeState
    func triggerHandshake(with peerID: PeerID)
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool
    func hasNoiseSession(with peerID: PeerID) -> Bool
    /// Our own Noise identity fingerprint.
    func noiseIdentityFingerprint() -> String

    // MARK: Identity store (fingerprints & encryption status)
    func setStoredFingerprint(_ fingerprint: String, for peerID: PeerID)
    func isVerifiedFingerprint(_ fingerprint: String) -> Bool
    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID)
    func cachedEncryptionStatus(for peerID: PeerID) -> EncryptionStatus?
    func setCachedEncryptionStatus(_ status: EncryptionStatus, for peerID: PeerID)
    func invalidateStoredEncryptionCache(for peerID: PeerID?)
    func socialIdentity(forFingerprint fingerprint: String) -> SocialIdentity?

    // MARK: Favorites
    /// The persisted favorite relationship for the peer's Noise static key, if any.
    func favoriteRelationship(forNoiseKey noiseKey: Data) -> FavoritesPersistenceService.FavoriteRelationship?
    /// The persisted favorite relationship for a short (ephemeral) peer ID, if any.
    func favoriteRelationship(forPeerID peerID: PeerID) -> FavoritesPersistenceService.FavoriteRelationship?

    // MARK: Geohash & Nostr
    var geoNicknames: [String: String] { get }
    var nostrKeyMapping: [PeerID: String] { get }
    /// Originating geohash bound to a GeoDM conversation, if recorded.
    func geohashForGeoDM(_ peerID: PeerID) -> String?
    func visibleGeohashPeople() -> [GeoPerson]
    /// Records the Nostr pubkey behind a (possibly virtual) peer ID.
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID)
    /// Learned 1:1 Nostr DM route for either a 64-hex or 16-hex peer ID, if any.
    func nostrRoute(forPeerID peerID: PeerID) -> NostrPeerRouteStore.Route?
    /// Persisted or cached 32-byte Noise static key for an offline 16-hex short peer ID, if unambiguous.
    func knownOfflineNoiseKey(forShortPeerID peerID: PeerID) -> Data?
    /// Noise static key bound to an account-DM `nostr_<16hex>` conversation, or `nil` for geohash DMs.
    func accountDMNoiseKey(for peerID: PeerID) -> Data?
    /// Verified 64-hex Nostr pubkey bound to `noiseKey` via a group member's `SignedNostrBinding`.
    func verifiedGroupMemberNostrPubkeyHex(forNoiseKey noiseKey: Data) -> String?
    /// Binds a GeoDM conversation key to the geohash whose derived identity owns it.
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID)
}

extension ChatPeerIdentityContext {
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {}
}

extension ChatViewModel: ChatPeerIdentityContext {
    // `privateChats`, `unreadPrivateMessages`, `selectedPrivateChatPeer`,
    // `selectedPrivateChatFingerprint`, `myPeerID`,
    // `activeChannel`, `connectedPeers`, `geoNicknames`,
    // `addSystemMessage(_:)`, `peerNickname(for:)`, `meshPeerNicknames()`,
    // `unifiedPeer(for:)`, `registerNostrKeyMapping(_:for:)`,
    // `visibleGeohashPeople()`, `markPrivateMessagesAsRead(from:)`,
    // and the conversation-store sync methods are shared requirements with
    // the other contexts or satisfied by existing `ChatViewModel` members.
    // The members below flatten nested service accesses into intent-named
    // calls.

    @discardableResult
    func consolidatePrivateMessages(for peerID: PeerID) -> Bool {
        // A folded `nostr_` account alias keeps its reads in its own thread records.
        let aliasThreadID = peerIdentityCoordinator.accountNostrPeerID(for: peerID)
            .flatMap(ScopedReadReceipt.threadID(for:))
        let aliasReads = scopedReadReceipts.lazy
            .filter { $0.threadID == aliasThreadID }
            .map(\.messageID)
        return privateChatManager.consolidateMessages(
            for: peerID,
            persistedReadReceipts: sentReadReceipts.union(aliasReads)
        )
    }

    func beginPrivateChatSession(with peerID: PeerID) {
        privateChatManager.startChat(with: peerID)
    }

    func unifiedIsBlocked(_ peerID: PeerID) -> Bool {
        unifiedPeerService.isBlocked(peerID)
    }

    /// Resolves a persisted 32-byte Noise key for an offline 16-hex short
    /// peer ID. Returns `nil` when no identity, or more than one, matches.
    /// Not a context requirement: `resolveStablePeerID` in the bootstrapper uses it.
    func resolveKnownNoiseKey(forShortPeerID peerID: PeerID) -> Data? {
        guard peerID.isShort else { return nil }
        let matches = identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
            .filter { $0.publicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength }
        return matches.count == 1 ? matches[0].publicKey : nil
    }

    func unifiedFingerprint(for peerID: PeerID) -> String? {
        unifiedPeerService.getFingerprint(for: peerID)
    }

    func unifiedPeerID(forNickname nickname: String) -> PeerID? {
        unifiedPeerService.getPeerID(for: nickname)
    }

    func noiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        meshService.getNoiseSessionState(for: peerID)
    }

    func triggerHandshake(with peerID: PeerID) {
        meshService.triggerHandshake(with: peerID)
    }

    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool {
        if case .established = meshService.getNoiseSessionState(for: peerID) { return true }
        return false
    }

    func hasNoiseSession(with peerID: PeerID) -> Bool {
        switch meshService.getNoiseSessionState(for: peerID) {
        case .established, .handshaking: return true
        case .none, .handshakeQueued, .failed: return false
        }
    }

    func noiseIdentityFingerprint() -> String {
        meshService.noiseIdentityFingerprint()
    }

    func setStoredFingerprint(_ fingerprint: String, for peerID: PeerID) {
        peerIdentityStore.setFingerprint(fingerprint, for: peerID)
    }

    func isVerifiedFingerprint(_ fingerprint: String) -> Bool {
        peerIdentityStore.isVerified(fingerprint)
    }

    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID) {
        peerIdentityStore.setEncryptionStatus(status, for: peerID)
    }

    func cachedEncryptionStatus(for peerID: PeerID) -> EncryptionStatus? {
        peerIdentityStore.cachedEncryptionStatus(for: peerID)
    }

    func setCachedEncryptionStatus(_ status: EncryptionStatus, for peerID: PeerID) {
        peerIdentityStore.setCachedEncryptionStatus(status, for: peerID)
    }

    func invalidateStoredEncryptionCache(for peerID: PeerID?) {
        peerIdentityStore.invalidateEncryptionCache(for: peerID)
    }

    func socialIdentity(forFingerprint fingerprint: String) -> SocialIdentity? {
        identityManager.getSocialIdentity(for: fingerprint)
    }

    // `favoriteRelationship(forNoiseKey:)` is shared with
    // `ChatPrivateConversationContext`; its witness lives in
    // `ChatPrivateConversationCoordinator.swift`.

    func favoriteRelationship(forPeerID peerID: PeerID) -> FavoritesPersistenceService.FavoriteRelationship? {
        FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID)
    }

    func nostrRoute(forPeerID peerID: PeerID) -> NostrPeerRouteStore.Route? {
        nostrPeerRouteStore.route(forPeerID: peerID)
    }

    func knownOfflineNoiseKey(forShortPeerID peerID: PeerID) -> Data? {
        guard peerID.prefix == .empty, peerID.isShort else { return nil }
        if let cached = cachedStablePeerID(for: peerID),
           (cached.prefix == .empty || cached.prefix == .noise),
           cached.isNoiseKeyHex,
           let noiseKey = cached.noiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return noiseKey
        }
        return resolveKnownNoiseKey(forShortPeerID: peerID)
    }

    func accountDMNoiseKey(for peerID: PeerID) -> Data? {
        guard peerID.isGeoDM,
              geoDMGeohashByPeerID[peerID] == nil,
              let mappedPubkey = nostrKeyMapping[peerID]?.lowercased(),
              NostrPeerInteropStore.shared.accountDMMode(
                  for: peerID, mappedPubkey: mappedPubkey, geohash: nil
              ) != nil else {
            return nil
        }
        return favoriteNoiseKey(forNostrPubkey: mappedPubkey)
            ?? hybridAccountDMConversationKey(forNostrPubkey: mappedPubkey)?.noiseKey
    }

    func verifiedGroupMemberNostrPubkeyHex(forNoiseKey noiseKey: Data) -> String? {
        guard noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else { return nil }
        let fingerprint = noiseKey.sha256Fingerprint()
        for group in groupStore.groups {
            for member in group.members where member.fingerprint == fingerprint {
                if let verified = verifiedGroupMemberDirectNostrRoute(for: member, in: group),
                   verified.noisePublicKey == noiseKey {
                    return verified.pubkeyHex
                }
            }
        }
        return nil
    }
}

@MainActor
final class ChatPeerIdentityCoordinator {
    private weak var context: (any ChatPeerIdentityContext)?

    init(context: any ChatPeerIdentityContext) {
        self.context = context
    }

    @MainActor
    func openMostRelevantPrivateChat() {
        guard let context else { return }
        let unreadSorted = context.unreadPrivateMessages
            .map { ($0, context.privateMessages(for: $0).last?.timestamp ?? Date.distantPast) }
            .sorted { $0.1 > $1.1 }
        if let target = unreadSorted.first?.0 {
            startPrivateChat(with: target)
            return
        }

        let recent = context.privateChats
            .map { (id: $0.key, ts: $0.value.last?.timestamp ?? Date.distantPast) }
            .sorted { $0.ts > $1.ts }
        if let target = recent.first?.id {
            startPrivateChat(with: target)
        }
    }

    @MainActor
    func isPeerBlocked(_ peerID: PeerID) -> Bool {
        context?.unifiedIsBlocked(peerID) ?? false
    }

    @MainActor
    func hasUnreadMessages(for peerID: PeerID, unreadPrivateMessages: Set<PeerID>? = nil) -> Bool {
        let unreadSet = unreadPrivateMessages ?? context?.unreadPrivateMessages ?? []
        guard !unreadSet.isEmpty else { return false }

        let aliases = peerUnreadAliases(for: peerID)
        let unreadContext = ChatUnreadPeerContext(
            peerID: peerID,
            noiseKeyPeerID: aliases.noiseKeyPeerID,
            nostrPeerID: aliases.nostrPeerID
        )

        return ChatUnreadStateResolver.hasUnreadMessages(
            for: unreadContext,
            unreadPrivateMessages: unreadSet
        )
    }

    /// Returns the authenticated aliases bound to `peerID` (unprefixed 64-hex
    /// Noise key and non-GeoDM `nostr_<16hex>` account-DM alias) so unread badge
    /// checks, conversation opening, and read-state clearing stay symmetric.
    @MainActor
    func peerUnreadAliases(for peerID: PeerID) -> (noiseKeyPeerID: PeerID?, nostrPeerID: PeerID?) {
        let aliases = resolvePeerAliases(for: peerID)
        return (
            noiseKeyPeerID: aliases.noiseKey.map { PeerID(hexData: $0) },
            nostrPeerID: aliases.nostrPeerID
        )
    }

    /// Returns the authenticated account-DM `nostr_<16hex>` alias bound to a
    /// mesh short ID or stable Noise-key peer ID, or `nil` for location GeoDMs,
    /// groups, or colliding Nostr key prefixes.
    @MainActor
    func accountNostrPeerID(for peerID: PeerID) -> PeerID? {
        guard isMeshOrNoisePeerID(peerID) else {
            return nil
        }
        return resolvePeerAliases(for: peerID).nostrPeerID
    }

    @MainActor
    func updatePrivateChatPeerIfNeeded() {
        guard let context,
              let chatFingerprint = context.selectedPrivateChatFingerprint,
              let currentPeerID = currentPeerID(forFingerprint: chatFingerprint) else {
            return
        }

        if let oldPeerID = context.selectedPrivateChatPeer, oldPeerID != currentPeerID {
            migrateChatState(from: oldPeerID, to: currentPeerID)
            context.selectedPrivateChatPeer = currentPeerID
            context.markPrivateChatRead(currentPeerID)
            context.markPrivateMessagesAsRead(from: currentPeerID)
        } else if context.selectedPrivateChatPeer == nil {
            context.selectedPrivateChatPeer = currentPeerID
            context.markPrivateChatRead(currentPeerID)
        } else {
            context.markPrivateChatRead(currentPeerID)
        }
    }

    @MainActor
    func startPrivateChat(with peerID: PeerID) {
        guard let context, peerID != context.myPeerID else { return }

        // Group chats are virtual conversations: no peer identity, favorites,
        // handshake, or message consolidation applies — just select the chat.
        if peerID.isGroup {
            context.selectedPrivateChatFingerprint = nil
            context.beginPrivateChatSession(with: peerID)
            context.markPrivateChatRead(peerID)
            return
        }

        // If an account-DM `nostr_<16hex>` row is now bound to a verified Noise
        // contact, open the canonical Noise-key conversation so history and
        // unread state consolidate across both aliases. Location GeoDMs return
        // `nil` from `accountDMNoiseKey(for:)` and stay isolated.
        let targetPeerID: PeerID
        if peerID.isGeoDM,
           let boundNoiseKey = validNoiseKey(context.accountDMNoiseKey(for: peerID)) {
            let candidateTarget = PeerID(hexData: boundNoiseKey)
            targetPeerID = accountNostrPeerID(for: candidateTarget) == peerID ? candidateTarget : peerID
        } else {
            targetPeerID = peerID
        }
        guard targetPeerID != context.myPeerID else { return }

        let peerNickname = context.peerNickname(for: targetPeerID) ?? "unknown"

        if context.unifiedIsBlocked(targetPeerID) {
            context.addSystemMessage(
                String(
                    format: String(
                        localized: "system.chat.blocked",
                        comment: "System message when starting chat fails because peer is blocked"
                    ),
                    locale: .current,
                    peerNickname
                )
            )
            return
        }

        // No mutual-favorite gate: store-and-forward (couriers, bridge drops,
        // retained outbox) only needs the recipient's noise key, so an
        // offline non-mutual favorite is still worth writing to — the router
        // decides what delivery looks like, not chat entry.

        _ = context.consolidatePrivateMessages(for: targetPeerID)

        if !targetPeerID.isGeoDM && !targetPeerID.isGeoChat {
            // Only initiate a BLE Noise handshake when the peer is actually
            // connected or reachable on the mesh; triggering a handshake for
            // remote Nostr or offline peers creates a doomed `.handshaking`
            // session (red lock.rotation icon) that sits stale until timeout.
            if context.isPeerConnected(targetPeerID) || context.isPeerReachable(targetPeerID) {
                switch context.noiseSessionState(for: targetPeerID) {
                case .none, .failed:
                    context.triggerHandshake(with: targetPeerID)
                case .handshakeQueued, .handshaking, .established:
                    break
                }
            }
        } else {
            SecureLogger.debug("GeoDM: skipping mesh handshake for virtual peerID=\(targetPeerID)", category: .session)
        }

        if let fingerprint = getFingerprint(for: targetPeerID) {
            context.setStoredFingerprint(fingerprint, for: targetPeerID)
            context.selectedPrivateChatFingerprint = fingerprint
        } else if let noiseKey = targetPeerID.noiseKey {
            // Offline 64-hex Noise-key chats (e.g. non-favorite persisted or
            // courier threads) still carry their static key, so retain the
            // fingerprint for automatic migration when the peer reconnects on BLE.
            context.selectedPrivateChatFingerprint = noiseKey.sha256Fingerprint()
        } else {
            context.selectedPrivateChatFingerprint = nil
        }
        context.beginPrivateChatSession(with: targetPeerID)
        context.markPrivateMessagesAsRead(from: targetPeerID)
    }

    @MainActor
    func endPrivateChat() {
        guard let context else { return }
        context.selectedPrivateChatPeer = nil
        context.selectedPrivateChatFingerprint = nil
    }

    @MainActor
    func handlePeerStatusUpdate() {
        updatePrivateChatPeerIfNeeded()
    }

    func handleFavoriteStatusChanged(_ notification: Notification) {
        _ = notification
        Task { @MainActor [weak self] in
            self?.updatePrivateChatPeerIfNeeded()
        }
    }

    @MainActor
    func updateEncryptionStatusForPeers() {
        guard let context else { return }
        for peerID in context.connectedPeers {
            updateEncryptionStatus(for: peerID)
        }
    }

    @MainActor
    func updateEncryptionStatus(for peerID: PeerID) {
        guard let context else { return }
        if context.hasEstablishedNoiseSession(with: peerID) {
            context.setEncryptionStatus(verifiedEncryptionStatus(for: peerID), for: peerID)
        } else if context.hasNoiseSession(with: peerID) {
            context.setEncryptionStatus(.noiseHandshaking, for: peerID)
        } else {
            context.setEncryptionStatus(nil, for: peerID)
        }

        invalidateEncryptionCache(for: peerID)
    }

    @MainActor
    func getEncryptionStatus(for peerID: PeerID) -> EncryptionStatus {
        guard let context else { return .none }
        if let cachedStatus = context.cachedEncryptionStatus(for: peerID) {
            return cachedStatus
        }

        // The status must reflect the LIVE session, never history. The old
        // mapping returned secured/verified for any peer whose fingerprint was
        // ever persisted — so after a cold launch or a handshake FAILURE the
        // DM header still showed a solid lock and the composer still claimed
        // "end-to-end encrypted" with no secure session in existence. A
        // remembered fingerprint changes what an established session upgrades
        // to (verified vs secured); it must not conjure a lock on its own.
        let sessionState = context.noiseSessionState(for: peerID)

        let status: EncryptionStatus
        switch sessionState {
        case .established:
            status = verifiedEncryptionStatus(for: peerID)
        case .handshaking, .handshakeQueued:
            status = .noiseHandshaking
        case .none:
            status = .noHandshake
        case .failed:
            status = .none
        }

        context.setCachedEncryptionStatus(status, for: peerID)
        return status
    }

    @MainActor
    func invalidateEncryptionCache(for peerID: PeerID? = nil) {
        context?.invalidateStoredEncryptionCache(for: peerID)
    }

    @MainActor
    func getFingerprint(for peerID: PeerID) -> String? {
        context?.unifiedFingerprint(for: peerID)
    }

    @MainActor
    func resolveNickname(for peerID: PeerID) -> String {
        guard !peerID.isEmpty else { return "unknown" }

        if !peerID.isHex {
            return peerID.id
        }

        if let context {
            // Local aliases outrank announced nicknames so a saved petname is
            // actually visible after the fingerprint sheet dismisses.
            if let fingerprint = getFingerprint(for: peerID),
               let identity = context.socialIdentity(forFingerprint: fingerprint),
               let petname = identity.localPetname,
               !petname.isEmpty {
                return petname
            }

            if let nickname = context.meshPeerNicknames()[peerID] {
                return nickname
            }

            if let fingerprint = getFingerprint(for: peerID),
               let identity = context.socialIdentity(forFingerprint: fingerprint) {
                return identity.claimedNickname
            }
        }

        let prefixLength = min(4, peerID.id.count)
        let prefix = String(peerID.id.prefix(prefixLength))
        return prefix.starts(with: "anon") ? "peer\(prefix)" : "anon\(prefix)"
    }

    @MainActor
    func getMyFingerprint() -> String {
        context?.noiseIdentityFingerprint() ?? ""
    }

    @MainActor
    func getPeerIDForNickname(_ nickname: String) -> PeerID? {
        guard let context else { return nil }
        // Queries arrive from typed commands and message content, so bring
        // them to the same canonical (NFC) form nicknames are stored in.
        let nickname = nickname.normalizedNickname
        switch context.activeChannel {
        case .location(let channel):
            // A location DM thread is keyed and bound to this channel's
            // geohash, so it is never the person's account DM thread.
            func locationConversationKey(for pubkey: String) -> PeerID {
                let conversationKey = PeerID(nostr_: pubkey, geohash: channel.geohash)
                context.registerNostrKeyMapping(pubkey, for: conversationKey)
                context.registerGeoDMGeohash(channel.geohash, for: conversationKey)
                return conversationKey
            }
            if nickname.contains("#") {
                let people = context.visibleGeohashPeople().filter {
                    $0.displayName.normalizedNickname == nickname
                }
                if people.count == 1, let person = people.first {
                    return locationConversationKey(for: person.id)
                }
            }

            let base = nickname
                .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map(String.init)?
                .lowercased() ?? nickname.lowercased()
            let geoMatches = context.geoNicknames.filter { $0.value.lowercased() == base }
            if geoMatches.count == 1, let pubkey = geoMatches.keys.first {
                return locationConversationKey(for: pubkey)
            }
            if geoMatches.count > 1 {
                return nil
            }

        case .mesh:
            break
        }

        return context.unifiedPeerID(forNickname: nickname)
    }

    @MainActor
    func nicknameForPeer(_ peerID: PeerID) -> String {
        guard let context else { return "anon" }
        if let name = context.peerNickname(for: peerID) {
            return name
        }
        if let favorite = context.favoriteRelationship(forPeerID: peerID),
           !favorite.peerNickname.isEmpty {
            return favorite.peerNickname
        }
        if let noiseKey = Data(hexString: peerID.id),
           let favorite = context.favoriteRelationship(forNoiseKey: noiseKey),
           !favorite.peerNickname.isEmpty {
            return favorite.peerNickname
        }
        // "anon" matches the default-nickname convention; "user" is banned copy.
        return "anon"
    }
}

private extension ChatPeerIdentityCoordinator {
    @MainActor
    func currentPeerID(forFingerprint fingerprint: String) -> PeerID? {
        guard let context else { return nil }
        for peerID in context.connectedPeers where getFingerprint(for: peerID) == fingerprint {
            return peerID
        }
        return nil
    }

    @MainActor
    func migrateChatState(from oldPeerID: PeerID, to newPeerID: PeerID) {
        // The store migration dedups by message ID, preserves timestamp
        // order, carries the unread flag, and removes the old chat.
        context?.migratePrivateChat(from: oldPeerID, to: newPeerID)
    }

    @MainActor
    func verifiedEncryptionStatus(for peerID: PeerID) -> EncryptionStatus {
        if let context,
           let fingerprint = getFingerprint(for: peerID),
           context.isVerifiedFingerprint(fingerprint) {
            return .noiseVerified
        }
        return .noiseSecured
    }

    func validNoiseKey(_ data: Data?) -> Data? {
        guard let data, data.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            return nil
        }
        return data
    }

    func isMeshOrNoisePeerID(_ peerID: PeerID) -> Bool {
        (peerID.prefix == .empty && (peerID.isShort || peerID.isNoiseKeyHex))
            || (peerID.prefix == .noise && peerID.isNoiseKeyHex)
    }

    @MainActor
    func resolvePeerAliases(for peerID: PeerID) -> (noiseKey: Data?, nostrPeerID: PeerID?) {
        guard let context else { return (nil, nil) }
        let peer = context.unifiedPeer(for: peerID)
        var resolvedNoiseKey = validNoiseKey(peer?.noisePublicKey)
        var resolvedNostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: peer?.nostrPublicKey)
            ?? FavoritesPersistenceService.nostrPubkeyHex(from: peer?.favoriteStatus?.peerNostrPublicKey)

        if resolvedNoiseKey == nil {
            resolvedNoiseKey = fallbackNoiseKey(for: peerID, unifiedPeer: peer)
        }

        if resolvedNostrHex == nil {
            let allowShortPeerLookup = peer == nil && peerID.prefix == .empty && peerID.isShort
            let favorite = resolvedNoiseKey.flatMap { context.favoriteRelationship(forNoiseKey: $0) }
                ?? (allowShortPeerLookup ? context.favoriteRelationship(forPeerID: peerID) : nil)
            if let favorite {
                resolvedNoiseKey = resolvedNoiseKey ?? validNoiseKey(favorite.peerNoisePublicKey)
                resolvedNostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: favorite.peerNostrPublicKey)
            }
        }

        let allowDirectRouteLookup = peer == nil && isMeshOrNoisePeerID(peerID)
        if resolvedNostrHex == nil, allowDirectRouteLookup || resolvedNoiseKey != nil {
            let route = (allowDirectRouteLookup ? context.nostrRoute(forPeerID: peerID) : nil)
                ?? resolvedNoiseKey.flatMap { context.nostrRoute(forPeerID: PeerID(hexData: $0)) }
            if let route {
                resolvedNoiseKey = resolvedNoiseKey ?? validNoiseKey(route.peerNoisePublicKey)
                resolvedNostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex)
            }
        }

        if resolvedNostrHex == nil, let noiseKey = resolvedNoiseKey {
            resolvedNostrHex = FavoritesPersistenceService.nostrPubkeyHex(
                from: context.verifiedGroupMemberNostrPubkeyHex(forNoiseKey: noiseKey)
            )
        }

        let validatedNostrPeerID: PeerID? = resolvedNostrHex.flatMap { nostrHex in
            let candidate = PeerID(nostr_: nostrHex)
            guard context.geohashForGeoDM(candidate) == nil else { return nil }
            if let mapped = context.nostrKeyMapping[candidate],
               FavoritesPersistenceService.nostrPubkeyHex(from: mapped) != nostrHex {
                return nil
            }
            return candidate
        }

        return (resolvedNoiseKey, validatedNostrPeerID)
    }

    @MainActor
    func fallbackNoiseKey(for peerID: PeerID, unifiedPeer: BitchatPeer?) -> Data? {
        guard let context else { return nil }
        if (peerID.prefix == .empty || peerID.prefix == .noise),
           peerID.isNoiseKeyHex,
           let directNoiseKey = validNoiseKey(peerID.noiseKey) {
            return directNoiseKey
        }
        if unifiedPeer == nil, peerID.prefix == .empty, peerID.isShort {
            return validNoiseKey(context.favoriteRelationship(forPeerID: peerID)?.peerNoisePublicKey)
                ?? validNoiseKey(context.nostrRoute(forPeerID: peerID)?.peerNoisePublicKey)
                ?? validNoiseKey(context.knownOfflineNoiseKey(forShortPeerID: peerID))
        }
        if peerID.isGeoDM {
            return validNoiseKey(context.accountDMNoiseKey(for: peerID))
        }
        return nil
    }
}

// MARK: - Refused signing keys

extension ChatPeerIdentityCoordinator {
    /// Prefix of a refused-key notice's ID. The rest is the refused key, so
    /// the store's per-chat ID index keeps it to one notice per offending key.
    static let refusedSigningKeyNoticeIDPrefix = "signing-key-refused-"
    /// No new notice while the chat holds one stamped this recently.
    static let refusedSigningKeyNoticeWindow: TimeInterval = 10 * 60
    /// Most notices a chat holds from the last `refusedSigningKeyNoticeLimitPeriod`.
    /// Private history persists, so a cap over all time would silence a
    /// chat for good.
    static let refusedSigningKeyNoticeLimit = 3
    static let refusedSigningKeyNoticeLimitPeriod: TimeInterval = 24 * 60 * 60

    /// The notice for a refused key. It reassures only when the kept key is
    /// one the person has reason to trust: bound inside an authenticated
    /// Noise session to a fingerprint they verified. A pinned key is only the
    /// first one seen and may be the impostor's, so otherwise the notice says
    /// so and points to verifying in person.
    static func refusedSigningKeyNoticeText(name: String, keptKeyIsVerified: Bool) -> String {
        if keptKeyIsVerified {
            return String(
                format: String(localized: "system.identity.signing_key_refused", defaultValue: "someone presented a different key for %@, and bitchat refused it. this chat keeps the key it already had.", comment: "Private-chat notice after bitchat refused an announce that claimed this contact's identity with a different signing key; placeholder is the contact's name. Shown only when the kept key is verified. The contact's key did not change: say refused, not changed"),
                locale: .current,
                name
            )
        }
        return String(
            format: String(localized: "system.identity.signing_key_refused_unverified", defaultValue: "someone presented a different key for %@, and bitchat refused it. this chat keeps the first key it saw, which may not be theirs. verify them in person to be sure.", comment: "Private-chat notice after bitchat refused an announce that claimed this contact's identity with a different signing key, when the key the chat kept is not verified; placeholder is the contact's name. Say refused, not changed, and keep the warning that the kept key may not be theirs"),
            locale: .current,
            name
        )
    }

    /// Warns in the contact's existing private chat that someone presented a
    /// different signing key for them and bitchat refused it. Nothing is
    /// migrated or trusted, and with no chat to warn in nothing is created.
    ///
    /// Signing keys cost nothing to generate, so a stream of fresh keys must
    /// not flood the chat. No notice is added while the chat holds one
    /// stamped within `refusedSigningKeyNoticeWindow` by this device's clock,
    /// and never more than `refusedSigningKeyNoticeLimit` a day. Neither
    /// check reads the chat's time-sorted order: a message dated ahead of the
    /// local clock sorts after every notice.
    @MainActor
    func warnOfRefusedSigningKey(
        for peerID: PeerID,
        noisePublicKey: Data,
        signingPublicKey: Data,
        reason: SigningKeyRefusalReason
    ) {
        guard let context,
              let chatID = existingPrivateChat(for: peerID, noisePublicKey: noisePublicKey) else {
            return
        }
        let now = Date()
        // Ages by this device's clock. A notice stamped ahead of `now` (the
        // clock moved back) has a negative age, so it counts as recent,
        // which errs toward silence.
        let noticeAges = context.privateMessages(for: chatID)
            .filter { $0.id.hasPrefix(Self.refusedSigningKeyNoticeIDPrefix) }
            .map { now.timeIntervalSince($0.timestamp) }
        guard noticeAges.filter({ $0 < Self.refusedSigningKeyNoticeLimitPeriod }).count < Self.refusedSigningKeyNoticeLimit,
              !noticeAges.contains(where: { $0 < Self.refusedSigningKeyNoticeWindow }) else {
            return
        }
        let keptKeyIsVerified = reason == .authenticatedKey
            && context.isVerifiedFingerprint(noisePublicKey.sha256Fingerprint())
        // The name comes from what this device already knows. The refused
        // announce reached neither the registry nor the persisted identity,
        // so the nickname it carried cannot appear here.
        let notice = BitchatMessage(
            id: Self.refusedSigningKeyNoticeIDPrefix + signingPublicKey.hexEncodedString(),
            sender: "system",
            content: Self.refusedSigningKeyNoticeText(
                name: resolveNickname(for: peerID),
                keptKeyIsVerified: keptKeyIsVerified
            ),
            timestamp: now,
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: context.peerNickname(for: peerID),
            senderPeerID: context.myPeerID
        )
        guard context.appendPrivateMessage(notice, to: chatID) else { return }
        if context.selectedPrivateChatPeer != chatID {
            context.markPrivateChatUnread(chatID)
        }
        SecureLogger.info(
            "⚠️ Warned in chat: refused signing key for \(peerID.id.prefix(8))… (\(reason))",
            category: .security
        )
    }
}

private extension ChatPeerIdentityCoordinator {
    /// The chat already held with this contact: the open one if it is theirs,
    /// else the first with messages under their mesh ID, full Noise key, or
    /// account Nostr alias (`accountNostrPeerID(for:)`, which also resolves
    /// favorite-backed aliases with no route entry).
    @MainActor
    func existingPrivateChat(for peerID: PeerID, noisePublicKey: Data) -> PeerID? {
        guard let context else { return nil }
        let noisePeerID = PeerID(hexData: noisePublicKey)
        var candidates = [peerID, noisePeerID]
        if let nostrPeerID = accountNostrPeerID(for: noisePeerID) {
            candidates.append(nostrPeerID)
        }
        if let selected = context.selectedPrivateChatPeer, candidates.contains(selected) {
            return selected
        }
        return candidates.first { !context.privateMessages(for: $0).isEmpty }
    }
}

/// Default for conforming test contexts that model chats as a dictionary;
/// `ChatViewModel` overrides with a store-direct lookup.
extension ChatPeerIdentityContext {
    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        privateChats[peerID] ?? []
    }
}
