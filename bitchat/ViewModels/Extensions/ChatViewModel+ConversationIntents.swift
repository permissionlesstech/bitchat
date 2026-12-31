//
// ChatViewModel+ConversationIntents.swift
// bitchat
//
// Private and public conversation store intents, durable private-chat clear
// transactions, and signed friend invite construction/acceptance.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitNostrCore
import BitFoundation
import BitLogger
import Foundation

struct PendingPrivateChatClear {
    let peerID: PeerID
    let sourceConversationID: ConversationID
    let messages: [BitchatMessage]
    let otherMessageIDs: Set<String>
    let localPeerID: PeerID
    let nickname: String
    let outgoingMedia: [BitchatMessage]
}

extension ChatViewModel {

    // MARK: - Private Conversation Store Intents
    // The sole mutation paths for private (direct) message state. Each op
    // forwards to the single-writer `ConversationStore`
    // (docs/CONVERSATION-STORE-DESIGN.md); the read-only `privateChats` /
    // `unreadPrivateMessages` views are derived from the same store.

    /// Appends a private message in timestamp order. Returns `false` when a
    /// message with the same ID is already in that chat (O(1) dedup via the
    /// conversation's ID index).
    @MainActor
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        let inserted = conversations.append(message, to: .directPeer(peerID))
        if inserted,
           ChessWireMessage.isChessWireMessage(message.content),
           message.senderPeerID != meshService.myPeerID {
            dispatchChessPacket(
                message.content,
                messageID: message.id,
                peerID: peerID,
                senderName: message.sender
            )
        }
        return inserted
    }

    /// Replace-or-append a private message by ID (media progress, mirrored
    /// copies); an existing message keeps its timeline position.
    @MainActor
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {
        conversations.upsertByID(message, in: .directPeer(peerID))
        if ChessWireMessage.isChessWireMessage(message.content),
           message.senderPeerID != meshService.myPeerID {
            dispatchChessPacket(
                message.content,
                messageID: message.id,
                peerID: peerID,
                senderName: message.sender
            )
        }
    }

    @MainActor
    func dispatchChessPacket(_ content: String, messageID: String, peerID: PeerID, senderName: String) {
        if isInitialPrivateHistoryRestorePending {
            pendingChessDispatch.append((content, messageID, peerID, senderName))
            return
        }
        ChessSessionManager.shared.handleIncomingMessage(
            content,
            messageID: messageID,
            fromPeer: peerID.id,
            senderName: senderName
        )
    }

    @MainActor
    func flushPendingChessDispatch() {
        let pending = pendingChessDispatch
        pendingChessDispatch.removeAll()
        for packet in pending {
            ChessSessionManager.shared.handleIncomingMessage(
                packet.content,
                messageID: packet.messageID,
                fromPeer: packet.peerID.id,
                senderName: packet.senderName
            )
        }
    }

    @MainActor
    func rewritePrivateSenderPeerID(from source: PeerID, to destination: PeerID) {
        conversations.rewriteSenderPeerID(from: source, to: destination, in: .directPeer(destination))
    }

    /// Applies a delivery status to a private message by ID. Returns `false`
    /// when the message is unknown or the update would downgrade the status
    /// (read beats delivered beats sent).
    @MainActor
    @discardableResult
    func setPrivateDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, peerID: PeerID) -> Bool {
        conversations.setDeliveryStatus(status, forMessageID: messageID, in: .directPeer(peerID))
    }

    /// Flags the peer's chat as unread (store unread state).
    @MainActor
    func markPrivateChatUnread(_ peerID: PeerID) {
        conversations.markUnread(.directPeer(peerID))
    }

    /// Flags the peer's chat as unread while preserving the earliest unread
    /// message boundary so opening the chat can land on the first unread row.
    @MainActor
    func markPrivateChatUnread(_ peerID: PeerID, firstUnreadMessageID: String?) {
        conversations.markUnread(.directPeer(peerID), firstUnreadMessageID: firstUnreadMessageID)
    }

    /// Clears the peer's unread flag (store unread state only; read-receipt
    /// sending stays in `PrivateChatManager.markAsRead`).
    @MainActor
    func markPrivateChatRead(_ peerID: PeerID) {
        conversations.markRead(.directPeer(peerID))
    }

    /// Returns outgoing media messages in `messages` owned by this device.
    @MainActor
    func outgoingMediaMessages(in messages: [BitchatMessage]) -> [BitchatMessage] {
        let localPeerID = meshService.myPeerID.toShort()
        let currentNickname = nickname
        let mediaPrefixes = [
            MimeType.Category.audio.messagePrefix,
            MimeType.Category.image.messagePrefix,
            MimeType.Category.file.messagePrefix
        ]
        return messages.filter { message in
            guard mediaPrefixes.contains(where: {
                message.content.hasPrefix($0)
            }) else {
                return false
            }
            if let senderPeerID = message.senderPeerID {
                return senderPeerID.toShort() == localPeerID
            }
            return message.sender == currentNickname
                || message.sender.hasPrefix(currentNickname + "#")
        }
    }

    /// Stops the delivery of cleared messages that still wait in the outbox,
    /// under any ID that the peer's queue can have.
    @MainActor
    func discardQueuedDMs(_ messages: [BitchatMessage], to peerID: PeerID) {
        let aliases = peerIdentityCoordinator.peerUnreadAliases(for: peerID)
        let peerIDs = [peerID, aliases.noiseKeyPeerID, aliases.nostrPeerID].compactMap { $0 }
        messageRouter.markDelivered(messages.map(\.id), for: peerIDs + peerIDs.map { $0.toShort() })
    }

    /// Empties the peer's chat but keeps the conversation alive (`/clear`).
    @MainActor
    func clearPrivateChat(_ peerID: PeerID) {
        privateConversationCoordinator.discardPendingGeohashDMs(for: peerID)
        let sourceConversationID = ConversationID.directPeer(peerID)
        // An active live-voice row owns an open FileHandle and may be
        // republished as frames/final media arrive. Treat it like an in-flight
        // arrival rather than unlinking its capture or removing its bubble.
        let messages = privateMessages(for: peerID).filter {
            !liveVoiceCoordinator.isLiveVoiceMessage($0)
        }
        let outgoingMedia = outgoingMediaMessages(in: messages)
        let localPeerID = meshService.myPeerID.toShort()
        let currentNickname = nickname

        // Send ownership is canceled at command time even when another clear
        // transaction is ahead in the queue. UI and files remain untouched
        // until this request's receiver journal commit succeeds.
        for message in outgoingMedia {
            mediaTransferCoordinator
                .cancelMediaTransferForConversationClear(
                    messageID: message.id
                )
        }

        queuedPrivateChatClears.append(PendingPrivateChatClear(
            peerID: peerID,
            sourceConversationID: sourceConversationID,
            messages: messages,
            otherMessageIDs: Set(
                privateChats
                    .filter { $0.key != peerID }
                    .flatMap { $0.value.map(\.id) }
            ),
            localPeerID: localPeerID,
            nickname: currentNickname,
            outgoingMedia: outgoingMedia
        ))
        startNextPrivateChatClearIfNeeded()
    }

    @MainActor
    private func startNextPrivateChatClearIfNeeded() {
        guard !privateChatClearInFlight,
              !queuedPrivateChatClears.isEmpty else {
            return
        }
        privateChatClearInFlight = true
        let request = queuedPrivateChatClears.removeFirst()
        let generation = privateChatClearGeneration
        performPrivateChatClear(
            request,
            generation: generation
        ) { [weak self] in
            guard let self,
                  self.privateChatClearGeneration == generation else {
                return
            }
            self.privateChatClearInFlight = false
            self.startNextPrivateChatClearIfNeeded()
        }
    }

    @MainActor
    private func performPrivateChatClear(
        _ request: PendingPrivateChatClear,
        generation: UInt64,
        completion: @escaping @MainActor () -> Void
    ) {
        guard privateChatClearGeneration == generation else {
            completion()
            return
        }
        let peerID = request.peerID
        let selectedConversationID = request.sourceConversationID
        let messagesToClear = request.messages
        guard !messagesToClear.isEmpty else {
            completion()
            return
        }

        // Capture the transaction's exact UI set before any off-main receipt
        // I/O. Messages arriving while the journal is written are not part of
        // this command and must remain visible.
        let capturedMessageIDs = Set(messagesToClear.map(\.id))
        let survivingMessageIDs = request.otherMessageIDs
        let mediaPrefixes = [
            MimeType.Category.audio.messagePrefix,
            MimeType.Category.image.messagePrefix,
            MimeType.Category.file.messagePrefix
        ]
        let localPeerID = request.localPeerID
        let isMedia: (BitchatMessage) -> Bool = { message in
            mediaPrefixes.contains(where: message.content.hasPrefix)
        }
        let isFromMe: (BitchatMessage) -> Bool = { [nickname = request.nickname] message in
            if let senderPeerID = message.senderPeerID {
                return senderPeerID.toShort() == localPeerID
            }
            return message.sender == nickname
                || message.sender.hasPrefix(nickname + "#")
        }

        let outgoingMedia = request.outgoingMedia

        let capturedExclusiveIDs =
            capturedMessageIDs.subtracting(survivingMessageIDs)
        let capturedIncomingMedia = messagesToClear.filter {
            isMedia($0) && !isFromMe($0)
        }
        let capturedStableMediaIDs = Set(
            capturedIncomingMedia.compactMap { message in
                PrivateMediaMessageIdentity.isStableID(message.id)
                    ? message.id
                    : nil
            }
        )

        func currentRemovalPlan() -> [ConversationID: Set<String>] {
            // Identity handoff removes the source conversation and inserts its
            // rows elsewhere. The old source may then be recreated by a new
            // arrival before journal I/O finishes, so consult the store's
            // message-ID reverse index across all direct conversations. Only IDs
            // exclusive at command time may follow a migration; shared aliases
            // remain outside the source.
            var plan: [ConversationID: Set<String>] = [:]
            for messageID in capturedMessageIDs {
                let isExclusive = capturedExclusiveIDs.contains(messageID)
                for conversationID in conversations.conversationIDs(forMessageID: messageID) {
                    guard case .direct = conversationID else { continue }
                    if conversationID == selectedConversationID || isExclusive {
                        plan[conversationID, default: []].insert(messageID)
                    }
                }
            }
            return plan
        }

        func hasRemainingCopy(
            of messageID: String,
            after plan: [ConversationID: Set<String>]
        ) -> Bool {
            conversations.conversationIDs(forMessageID: messageID).contains { conversationID in
                guard case .direct = conversationID else { return false }
                return plan[conversationID]?.contains(messageID) != true
            }
        }

        @MainActor
        func continueClear(
            persisted: Bool,
            durableStableIDs: Set<String>
        ) {
            guard privateChatClearGeneration == generation else {
                completion()
                return
            }
            guard persisted else {
                SecureLogger.error(
                    "Refusing to clear private chat without durable media tombstones peer=\(peerID.id.prefix(8))…",
                    category: .session
                )
                notifyPrivateMediaDeletionRefused(peerID: peerID)
                completion()
                return
            }

            let plan = currentRemovalPlan()
            let newlyLastStableIDs = Set(
                capturedStableMediaIDs.filter {
                    !durableStableIDs.contains($0)
                        && !hasRemainingCopy(of: $0, after: plan)
                }
            )
            if !newlyLastStableIDs.isEmpty {
                persistDeletedPrivateMedia(
                    messageIDs: Array(newlyLastStableIDs).sorted()
                ) { persisted in
                    continueClear(
                        persisted: persisted,
                        durableStableIDs:
                            durableStableIDs.union(newlyLastStableIDs)
                    )
                }
                return
            }

            // A stable receiver tombstone is global for that message ID.
            // Remove any alias that arrived while journal I/O was in flight.
            if !durableStableIDs.isEmpty {
                let directConversationIDs = conversations
                    .conversationsByID.keys.filter {
                        if case .direct = $0 { return true }
                        return false
                    }
                for conversationID in directConversationIDs {
                    conversations.removeMessages(from: conversationID) {
                        durableStableIDs.contains($0.id)
                    }
                }
            }

            // Outgoing media mirrors the incoming alias protection: an ID
            // whose copy survives in a conversation this clear does not
            // touch (identity-alias handoff) keeps that bubble and its local
            // file. Only IDs with no surviving copy are removed from every
            // direct conversation and have their payload unlinked.
            let outgoingPlan = currentRemovalPlan()
            discardQueuedDMs(messagesToClear, to: peerID)
            let removableOutgoingMedia = outgoingMedia.filter {
                !hasRemainingCopy(of: $0.id, after: outgoingPlan)
            }
            for message in removableOutgoingMedia {
                mediaTransferCoordinator.cleanupOutgoingLocalFile(
                    forMessage: message
                )
            }
            let removableOutgoingIDs = Set(
                removableOutgoingMedia.map(\.id)
            )
            if !removableOutgoingIDs.isEmpty {
                let directConversationIDs = conversations
                    .conversationsByID.keys.filter {
                        if case .direct = $0 { return true }
                        return false
                    }
                for conversationID in directConversationIDs {
                    conversations.removeMessages(from: conversationID) {
                        removableOutgoingIDs.contains($0.id)
                    }
                }
            }

            // Stable payload cleanup belongs entirely to the durable receiver
            // journal. Legacy/raw incoming payloads have no durable identity,
            // so once their bubbles are gone the transport's gated cleanup
            // decides per basename: unlink when unreferenced, or leave any
            // pending/reserved path for bounded quota cleanup.
            let finalPlan = currentRemovalPlan()

            for (conversationID, messageIDs) in finalPlan {
                conversations.removeMessages(from: conversationID) {
                    messageIDs.contains($0.id)
                }
            }
            cleanupLegacyIncomingMediaPayloads(for: capturedIncomingMedia)
            cleanupRemoteEncryptedMediaPayloads(for: messagesToClear)
            completion()
        }

        let initialPlan = currentRemovalPlan()
        let initialStableIDs = Set(
            capturedStableMediaIDs.filter {
                !hasRemainingCopy(of: $0, after: initialPlan)
            }
        )
        persistDeletedPrivateMedia(
            messageIDs: Array(initialStableIDs).sorted()
        ) { persisted in
            continueClear(
                persisted: persisted,
                durableStableIDs: initialStableIDs
            )
        }
    }

    /// Removes the peer's chat entirely, including unread state.
    @MainActor
    func removePrivateChat(_ peerID: PeerID) {
        privateConversationCoordinator.discardPendingGeohashDMs(for: peerID)
        let removedMessages = privateMessages(for: peerID)
        conversations.removeConversation(.directPeer(peerID))
        cleanupRemoteEncryptedMediaPayloads(for: removedMessages)
    }

    /// Deletes cached decrypted remote-media files for `removedMessages` whose
    /// plaintext hash is no longer referenced by any surviving conversation.
    @MainActor
    private func cleanupRemoteEncryptedMediaPayloads(for removedMessages: [BitchatMessage]) {
        let descriptors = removedMessages.compactMap {
            EncryptedRemoteMedia.parseMarker(from: $0.content)
        }
        guard !descriptors.isEmpty else { return }

        var survivingCacheKeys = Set<String>()
        for conversation in conversations.conversationsByID.values {
            for message in conversation.messages {
                if let surviving = EncryptedRemoteMedia.parseMarker(from: message.content),
                   let cacheKey = BlossomMediaService.decryptedCacheKey(for: surviving) {
                    survivingCacheKeys.insert(cacheKey)
                }
            }
        }

        for descriptor in descriptors {
            guard let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor),
                  !survivingCacheKeys.contains(cacheKey) else {
                continue
            }
            BlossomMediaService.shared.invalidateEncryptedMediaCache(for: descriptor)
        }
    }

    /// Moves all messages from `oldPeerID`'s chat into `newPeerID`'s chat
    /// (ephemeral↔stable peer-ID handoff): dedups by ID, preserves order,
    /// carries unread state, migrates disappearing timer with strictest-wins
    /// reconciliation, and removes the old chat.
    @MainActor
    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID) {
        guard conversations.conversationsByID[.directPeer(oldPeerID)] != nil
                || encryptedHistoryStore.timer(for: oldPeerID) != .off else { return }
        encryptedHistoryStore.migrateTimer(from: oldPeerID, to: newPeerID)
        conversations.migrateConversation(from: .directPeer(oldPeerID), to: .directPeer(newPeerID))
        ChessSessionManager.shared.migratePeerKey(from: oldPeerID.id, to: newPeerID.id)
        pruneExpiredPrivateMessages(for: newPeerID)
        scheduleNextExpirationSweep()
    }

    /// Reconciles the destination peer ID's disappearing timer with the source
    /// without removing the source (used for partial migrations).
    @MainActor
    func reconcileDisappearingTimer(from sourcePeerID: PeerID, to destinationPeerID: PeerID) {
        encryptedHistoryStore.reconcileTimer(from: sourcePeerID, to: destinationPeerID)
        pruneExpiredPrivateMessages(for: destinationPeerID)
        scheduleNextExpirationSweep()
    }

    /// A single private chat's timeline, read straight from the store —
    /// an O(1) lookup that skips the `privateChats` dictionary build. The
    /// context protocols' simple per-peer reads dispatch here.
    @MainActor
    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
    }

    /// `true` when the private chat of one of `peerIDs` contains `messageID`
    /// (O(1) per peer via the store's ID indexes).
    @MainActor
    func privateChatsContainMessage(withID messageID: String, inAnyOf peerIDs: [PeerID]) -> Bool {
        peerIDs.contains { peerID in
            conversations.conversationsByID[.directPeer(peerID)]?.containsMessage(withID: messageID) == true
        }
    }

    /// Removes a message by ID from every private chat that contains it,
    /// dropping chats that become empty. Returns the removed message, if any.
    @MainActor
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage? {
        privateConversationCoordinator.discardPendingGeohashDM(messageID: messageID)
        var removed: BitchatMessage?
        for id in Array(conversations.conversationIDs(forMessageID: messageID)) {
            guard case .direct = id else { continue }
            let message = conversations.removeMessage(withID: messageID, from: id)
            removed = removed ?? message
            if conversations.conversationsByID[id]?.messages.isEmpty == true {
                conversations.removeConversation(id)
            }
        }
        return removed
    }

    // MARK: - Public Conversation Store Intents
    // The sole mutation paths for public (mesh/geohash) message state,
    // mirroring the private intents above. The store's per-conversation cap
    // and timestamp-ordered insert replace `PublicTimelineStore`'s trim and
    // the pipeline's late-insert positioning; the read-only `messages` shim
    // is derived from the same store.

    /// Appends a public message in timestamp order. Returns `false` when a
    /// message with the same ID is already in that conversation (O(1) dedup
    /// via the conversation's ID index).
    @MainActor
    @discardableResult
    func appendPublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) -> Bool {
        conversations.append(message, to: conversationID)
    }

    @MainActor
    @discardableResult
    func appendPublicMessages(_ messages: [BitchatMessage], to conversationID: ConversationID) -> [BitchatMessage] {
        conversations.appendBatch(messages, to: conversationID)
    }

    /// Appends a geohash message if absent. Returns `true` when stored
    /// (the legacy `PublicTimelineStore.appendIfAbsent` contract).
    @MainActor
    @discardableResult
    func appendGeohashMessageIfAbsent(_ message: BitchatMessage, toGeohash geohash: String) -> Bool {
        conversations.append(message, to: .geohash(geohash.lowercased()))
    }

    /// A public (mesh/geohash) channel's full timeline.
    @MainActor
    func publicMessages(for channel: ChannelID) -> [BitchatMessage] {
        conversations.conversation(for: ConversationID(channelID: channel)).messages
    }

    /// `true` when the conversation contains a message with `messageID`.
    @MainActor
    func publicConversationContainsMessage(withID messageID: String, in conversationID: ConversationID) -> Bool {
        conversations.conversationsByID[conversationID]?.containsMessage(withID: messageID) ?? false
    }

    @MainActor
    func bridgeInjectedPublicMessageIsPresent(withID messageID: String) -> Bool {
        publicMessagePipeline.containsMessage(withID: messageID) ||
            publicConversationContainsMessage(withID: messageID, in: .mesh)
    }

    /// Removes a message by ID from whichever public conversation contains
    /// it. Returns the removed message, if any.
    @MainActor
    @discardableResult
    func removePublicMessage(withID messageID: String) -> BitchatMessage? {
        publicMessagePipeline.removeMessage(withID: messageID)
        return conversations.removePublicMessage(withID: messageID)
    }

    /// Replaces an unauthenticated bridge alias with a later authenticated
    /// radio row. In addition to both storage layers, clear the content-window
    /// marker written by an already-flushed alias or it would suppress the
    /// genuine row during the next public-message batch.
    @MainActor
    func removeBridgeInjectedPublicMessage(withID messageID: String) {
        publicMessagePipeline.removeMessage(withID: messageID)
        guard let removed = conversations.removePublicMessage(withID: messageID) else { return }
        deduplicationService.forgetContent(removed.content, ifRecordedAt: removed.timestamp)
    }

    /// Removes every message matching `predicate` from a geohash
    /// conversation (block-user purge).
    @MainActor
    func removePublicMessages(fromGeohash geohash: String, where predicate: (BitchatMessage) -> Bool) {
        conversations.removeMessages(from: .geohash(geohash.lowercased()), where: predicate)
    }

    /// Empties a public conversation's timeline (`/clear`).
    @MainActor
    func clearPublicConversation(_ conversationID: ConversationID) {
        conversations.clear(conversationID)
    }

    func purgeArchivedPublicMessages() {
        (meshService as? MeshPublicArchiving)?.purgeAllArchivedPublicMessages()
    }

    /// Account bindings can come from either a direct route or a verified group member.
    @MainActor
    var nostrBindingStoresLoaded: Bool {
        nostrPeerRouteStore.hasCompleteRouteState && groupStore.hasCompleteRosterState
    }

    // MARK: - Friend Invites

    @MainActor
    func buildMyFriendInvite() -> FriendInvite? {
        let noisePubKey = meshService.noiseStaticPublicKeyData()
        let signingPubKey = meshService.noiseSigningPublicKeyData()
        guard noisePubKey.count == 32,
              signingPubKey.count == 32,
              let nostrIdentity = try? idBridge.getCurrentNostrIdentity() else {
            cachedMyFriendInvite = nil
            return nil
        }
        let nostrHex = nostrIdentity.publicKeyHex
        if let cached = cachedMyFriendInvite,
           cached.nickname == nickname,
           cached.noisePublicKey == noisePubKey,
           cached.signingPublicKey == signingPubKey,
           cached.nostrPubkeyHex == nostrHex {
            return cached.invite
        }
        guard let invite = FriendInvite.makeSigned(
            nickname: nickname,
            noisePublicKey: noisePubKey,
            signingPublicKey: signingPubKey,
            nostrIdentity: nostrIdentity,
            signWithEd25519: { [meshService] in meshService.noiseSignData($0) }
        ) else {
            return nil
        }
        cachedMyFriendInvite = (
            nickname: nickname,
            noisePublicKey: noisePubKey,
            signingPublicKey: signingPubKey,
            nostrPubkeyHex: nostrHex,
            invite: invite
        )
        return invite
    }

    /// True when this device already stores a Nostr pubkey for `noiseKey` that
    /// differs from `nostrPubkey`: in Favorites, in the Nostr route store, or
    /// as a verified group binding. Invite bundles, invite links and crew links
    /// do not replace a stored npub. Only a Noise session for `noiseKey` may
    /// change it.
    /// While either store is still loading, it answers `true`: callers wait
    /// for the load first (`runAfterNostrBindingStoresLoad`).
    @MainActor
    func storedNostrPubkeyDiffers(forNoiseKey noiseKey: Data, from nostrPubkey: String) -> Bool {
        guard nostrBindingStoresLoaded else { return true }
        let incomingHex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey)
        var storedHexes: [String] = []
        if let favoriteHex = FavoritesPersistenceService.nostrPubkeyHex(
            from: FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)?.peerNostrPublicKey
        ) {
            storedHexes.append(favoriteHex)
        }
        if let routeHex = nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: noiseKey) {
            storedHexes.append(routeHex)
        }
        let fingerprint = noiseKey.sha256Fingerprint()
        for group in groupStore.groups {
            if let verifiedHex = locallyVerifiedGroupMemberNostrHex(forFingerprint: fingerprint, in: group) {
                storedHexes.append(verifiedHex)
            }
        }
        return storedHexes.contains { $0 != incomingHex }
    }

    @MainActor
    private func locallyVerifiedGroupMemberNostrHex(
        forFingerprint fingerprint: String,
        in group: BitchatGroup
    ) -> String? {
        guard groupStore.isLocallyParticipated(groupID: group.groupID),
              let member = group.members.first(where: { $0.fingerprint == fingerprint }),
              let verifiedHex = groupStore.verifiedMemberNostrPubkeyHex(inGroup: group.groupID, member: member) else {
            return nil
        }
        let shortPeerID = PeerID(str: String(fingerprint.prefix(16)))
        let localSigningKey = identityManager.sessionBoundSigningPublicKey(forFingerprint: fingerprint)
            ?? identityManager
                .getCryptoIdentitiesByPeerIDPrefix(shortPeerID)
                .first(where: { $0.fingerprint == fingerprint })?
                .signingPublicKey
        guard let localSigningKey, localSigningKey == member.signingKey else {
            return nil
        }
        return verifiedHex
    }

    /// True when `noiseKey` is already known locally via Favorites, identity
    /// cache, Noise-authenticated signing key pins, any private group roster,
    /// or an existing direct conversation — even if it does not yet have a
    /// bound Nostr `npub`.
    @MainActor
    func isNoiseKeyLocallyKnown(_ noiseKey: Data) -> Bool {
        guard noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else { return false }
        if FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) != nil {
            return true
        }
        if nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: noiseKey) != nil {
            return true
        }
        let fingerprint = noiseKey.sha256Fingerprint()
        let shortPeerID = PeerID(str: String(fingerprint.prefix(16)))
        let existingCryptoIdentity = identityManager
            .getCryptoIdentitiesByPeerIDPrefix(shortPeerID)
            .first(where: { $0.fingerprint == fingerprint })
        if existingCryptoIdentity != nil
            || identityManager.authenticatedSigningPublicKey(forFingerprint: fingerprint) != nil {
            return true
        }
        if groupStore.groups.contains(where: { group in
            groupStore.isLocallyParticipated(groupID: group.groupID)
                && group.members.contains(where: { $0.fingerprint == fingerprint })
        }) {
            return true
        }
        let stablePeerID = PeerID(hexData: noiseKey)
        if conversations.hasConversation(for: .directPeer(stablePeerID))
            || conversations.hasConversation(for: .directPeer(shortPeerID)) {
            return true
        }
        return false
    }

    /// Validates whether an unauthenticated-for-Noise channel (a Nostr
    /// `[FAVORITED]` acceptance DM, a `FriendInvite` link, or a `CrewInvite`
    /// link) may bind `(noiseKey, signingKey)` to `nostrNpub`.
    ///
    /// - Always fails closed while binding stores are still loading.
    /// - Rejects any `npub` already bound to a different `noiseKey`, or any
    ///   `noiseKey` already bound to a different `npub`.
    /// - Rejects any `signingKey` that conflicts with an already-pinned
    ///   cryptographic identity or Noise-authenticated signing key.
    /// - If `noiseKey` is already locally known WITHOUT a stored `npub` (e.g.,
    ///   a BLE-only contact, BLE favorite, BLE DM peer, or BLE group member),
    ///   rejects the binding unless the payload carries a verified Ed25519
    ///   co-signature matching our locally Noise-authenticated signing key for
    ///   `noiseKey` — preventing zero-click Nostr identity/route hijacking and
    ///   group key exfiltration against BLE-known peers.
    @MainActor
    func canBindNostrIdentityFromUnauthenticatedChannel(
        noiseKey: Data,
        signingKey: Data,
        nostrNpub: String,
        hasVerifiedEd25519Binding: Bool
    ) -> Bool {
        guard nostrBindingStoresLoaded,
              noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
              signingKey.count == 32,
              let incomingHex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrNpub) else {
            return false
        }
        if let existingOwner = favoriteNoiseKey(forNostrPubkey: nostrNpub),
           existingOwner != noiseKey {
            return false
        }
        if storedNostrPubkeyDiffers(forNoiseKey: noiseKey, from: nostrNpub) {
            return false
        }
        let fingerprint = noiseKey.sha256Fingerprint()
        let shortPeerID = PeerID(str: String(fingerprint.prefix(16)))
        let existingPinned = identityManager
            .getCryptoIdentitiesByPeerIDPrefix(shortPeerID)
            .first(where: { $0.fingerprint == fingerprint })?
            .signingPublicKey
        if let existingPinned,
           existingPinned != signingKey {
            return false
        }
        if let authSigningKey = identityManager.authenticatedSigningPublicKey(forFingerprint: fingerprint),
           authSigningKey != signingKey {
            return false
        }

        // Check whether this Noise key already has this exact Nostr pubkey bound.
        let alreadyBoundToSameNpub: Bool = {
            if let favHex = FavoritesPersistenceService.nostrPubkeyHex(
                from: FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)?.peerNostrPublicKey
            ), favHex == incomingHex {
                return true
            }
            if nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: noiseKey) == incomingHex {
                return true
            }
            return groupStore.groups.contains { group in
                locallyVerifiedGroupMemberNostrHex(forFingerprint: fingerprint, in: group) == incomingHex
            }
        }()
        if alreadyBoundToSameNpub {
            return true
        }

        // Known BLE-only / unbound peer: require a verified Ed25519 co-signature
        // from our locally Noise-authenticated (session-bound, never merely vouched)
        // signing key (never TOFU).
        if isNoiseKeyLocallyKnown(noiseKey) {
            guard hasVerifiedEd25519Binding,
                  let authSigningKey = identityManager.sessionBoundSigningPublicKey(forFingerprint: fingerprint),
                  authSigningKey == signingKey else {
                SecureLogger.warning(
                    "🚫 Rejecting unauthenticated Nostr binding onto locally known BLE Noise key \(fingerprint.prefix(8))…",
                    category: .security
                )
                return false
            }
        }
        return true
    }

    /// Waits for the first load of both stores. `false` when either stays unreadable.
    @MainActor
    func waitForNostrBindingStores() async -> Bool {
        let routesReady = await nostrPeerRouteStore.waitForCompleteRouteState()
        let groupsReady = await groupStore.waitForInboundState()
        return routesReady && groupsReady
    }

    /// Runs `body` now when both stores have loaded; otherwise after their
    /// first load. Drops `body` when either store stays unreadable.
    @MainActor
    func runAfterNostrBindingStoresLoad(_ body: @escaping @MainActor () -> Void) {
        if nostrBindingStoresLoaded {
            body()
            return
        }
        Task { @MainActor [weak self] in
            guard let self, await self.waitForNostrBindingStores() else { return }
            body()
        }
    }

    @MainActor
    func acceptFriendInvite(_ invite: FriendInvite) -> Result<PeerID, FriendInviteError> {
        let myNoiseKey = meshService.noiseStaticPublicKeyData()
        guard myNoiseKey.count == 32 else {
            return .failure(.missingOwnIdentity)
        }
        if myNoiseKey == invite.noisePublicKey {
            return .failure(.cannotInviteSelf)
        }
        if !canBindNostrIdentityFromUnauthenticatedChannel(
            noiseKey: invite.noisePublicKey,
            signingKey: invite.signingPublicKey,
            nostrNpub: invite.nostrNpub,
            hasVerifiedEd25519Binding: invite.hasVerifiedEd25519Binding
        ) {
            SecureLogger.warning("🚫 Rejecting invite link with conflicting or unverified binding for a known Noise key", category: .security)
            return .failure(.invalidLink)
        }

        let fingerprint = invite.noiseFingerprint
        identityManager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: invite.noisePublicKey,
            signingPublicKey: invite.signingPublicKey,
            claimedNickname: invite.nickname
        )

        // Accepting someone's personal invite link establishes mutual Nostr
        // reachability immediately (single atomic Keychain write + notification)
        // and sends our signed identity bundle so the remote inviter can verify
        // and store our Noise/signing/Nostr keys.
        FavoritesPersistenceService.shared.establishMutualFavorite(
            peerNoisePublicKey: invite.noisePublicKey,
            peerNostrPublicKey: invite.nostrNpub,
            peerNickname: invite.nickname
        )
        nostrPeerRouteStore.upsert(
            noisePublicKey: invite.noisePublicKey,
            nostrPubkey: invite.nostrNpub,
            nickname: invite.nickname
        )
        syncDirectNostrRoutes()

        if let (hrp, data) = try? Bech32.decode(invite.nostrNpub), hrp == "npub" {
            registerNostrKeyMapping(data.hexEncodedString(), for: invite.stablePeerID)
        }

        // Emit the `:ed25519=` co-signature (encoded via `0x02` extended TLV over
        // Nostr) when replying to a co-signed invite; preserve the 250-byte `0x01`
        // legacy shape when accepting a legacy link from an older client.
        let acceptancePayload = buildMyFriendInvite()?.favoriteAcceptancePayload(
            includeEd25519Binding: invite.ed25519BindingSignature != nil
        )
        if isNostrDMRelayConnected(),
           let acceptancePayload,
           let nostrTransport = messageRouter.nostrTransport {
            nostrTransport.sendFriendInviteAcceptance(
                to: invite.stablePeerID,
                payload: acceptancePayload
            )
        } else {
            messageRouter.sendFavoriteNotification(
                to: invite.stablePeerID,
                isFavorite: true,
                recipientNpubHint: invite.nostrNpub,
                customFavoritePayload: acceptancePayload
            )
        }
        unifiedPeerService.refreshPeers()
        startPrivateChat(with: invite.stablePeerID)
        return .success(invite.stablePeerID)
    }

    @MainActor
    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite, pinSigningKey: Bool = true) {
        if pinSigningKey {
            identityManager.upsertCryptographicIdentity(
                fingerprint: invite.noiseFingerprint,
                noisePublicKey: invite.noisePublicKey,
                signingPublicKey: invite.signingPublicKey,
                claimedNickname: invite.nickname
            )
        }
        nostrPeerRouteStore.upsert(
            noisePublicKey: invite.noisePublicKey,
            nostrPubkey: invite.nostrNpub,
            nickname: invite.nickname
        )
        syncDirectNostrRoutes()
        if let (hrp, data) = try? Bech32.decode(invite.nostrNpub), hrp == "npub" {
            registerNostrKeyMapping(data.hexEncodedString(), for: invite.stablePeerID)
        }
        unifiedPeerService.refreshPeers()
    }
}
