//
// ChatViewModel+InboxManagement.swift
// bitchat
//

import BitFoundation
import Foundation

extension ChatViewModel {
    func canonicalMuteKey(for peerID: PeerID) -> String {
        peerIdentityCoordinator.conversationPolicyKeys(for: peerID).canonicalKey
    }

    func isConversationMuted(for peerID: PeerID, in defaults: UserDefaults = .standard) -> Bool {
        let muted = InboxMutedChats.mutedKeys(in: defaults)
        guard !muted.isEmpty else { return false }
        let keys = peerIdentityCoordinator.conversationPolicyKeys(for: peerID)
        if muted.contains(keys.canonicalKey) {
            return true
        }
        return keys.legacyAliasKeys.contains { muted.contains($0) }
    }

    /// Toggles notification/audio mute using `canonicalMuteKey(for:)` while
    /// migrating/clearing any legacy raw-ID mute entry so existing users can
    /// always unmute offline non-favorite conversations.
    @discardableResult
    func toggleConversationMute(for peerID: PeerID, in defaults: UserDefaults = .standard) -> Bool {
        let keys = peerIdentityCoordinator.conversationPolicyKeys(for: peerID)
        let muted = InboxMutedChats.mutedKeys(in: defaults)
        let wasMuted = muted.contains(keys.canonicalKey)
            || keys.legacyAliasKeys.contains { muted.contains($0) }
        if wasMuted {
            unmuteConversation(for: peerID, in: defaults)
            return false
        }
        InboxMutedChats.toggle(keys.canonicalKey, in: defaults)
        return true
    }

    /// Removes every key that `isConversationMuted(for:in:)` reads: the
    /// canonical key and all legacy alias keys.
    func unmuteConversation(for peerID: PeerID, in defaults: UserDefaults = .standard) {
        let keys = peerIdentityCoordinator.conversationPolicyKeys(for: peerID)
        InboxMutedChats.unmute(keys.canonicalKey, in: defaults)
        for alias in keys.legacyAliasKeys {
            InboxMutedChats.unmute(alias, in: defaults)
        }
    }

    func setInboxConversationUnread(_ unread: Bool, for peerID: PeerID, pinKey: String) {
        completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
        let targetFingerprint = peerID.isGroup
            ? nil
            : (getFingerprint(for: peerID) ?? (pinKey != peerID.id ? pinKey : nil))
        var targetPeerIDs: Set<PeerID> = [peerID]
        if let targetFingerprint {
            for (id, _) in conversations.conversationsByID {
                guard case .direct(let handle) = id else { continue }
                let candidate = handle.routingPeerID
                if getFingerprint(for: candidate) == targetFingerprint {
                    targetPeerIDs.insert(candidate)
                }
            }
        }
        for target in targetPeerIDs {
            if unread {
                markPrivateChatUnread(target)
            } else {
                markPrivateChatRead(target)
            }
        }
        flushPersistedPrivateHistorySynchronously()
    }

    /// Deletes a chat from the Chats inbox: leaves the group (for groups) or
    /// removes all matching direct conversation history, timer, pin, mute,
    /// favorite entry, and learned Nostr route (for 1:1 DMs), then flushes
    /// encrypted history to disk.
    func deleteInboxConversation(peerID: PeerID, pinKey: String, isGroup: Bool) {
        completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
        InboxPinnedChats.unpin(pinKey)
        InboxMutedChats.unmute(pinKey)
        if peerID.id != pinKey {
            InboxPinnedChats.unpin(peerID.id)
            InboxMutedChats.unmute(peerID.id)
        }

        if isGroup {
            let groupMessages = conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
            _ = groupCoordinator.leaveGroup(peerID: peerID)
            invalidateEncryptedRemoteMedia(in: groupMessages)
            cleanupLocalBLEMedia(in: groupMessages)
            encryptedHistoryStore.setTimer(.off, for: peerID)
            PTTSettings.clearChatAutoListenPolicies(
                forKeys: [autoListenPolicyKey(for: peerID), pinKey, peerID.id] + autoListenPolicyFallbackKeys(for: peerID)
            )
            flushPersistedPrivateHistorySynchronously()
            return
        }

        // The sender's pubkey is shared with the account and other location threads.
        // Delete and tombstone a location thread by its own conversation key only.
        let isLocationThread = peerID.isGeoDM && geoDMGeohashByPeerID[peerID] != nil
        let isEligibleNoisePeer = peerIdentityCoordinator.isMeshOrNoisePeerID(peerID)
        let isAccountDM = peerID.isGeoDM && !isLocationThread
        let pinKeyFingerprint: String? = {
            guard pinKey != peerID.id, isEligibleNoisePeer || isAccountDM else { return nil }
            let candidate = PeerID(str: pinKey)
            return (candidate.prefix == .empty && candidate.isNoiseKeyHex) ? pinKey.lowercased() : nil
        }()
        let policyKeys = peerIdentityCoordinator.conversationPolicyKeys(for: peerID)
        let resolvedMeshNoiseKey: Data? = {
            guard isEligibleNoisePeer else { return nil }
            if peerID.isNoiseKeyHex,
               let directKey = peerID.noiseKey,
               directKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return directKey
            }
            if let liveKey = noisePublicKey(for: peerID),
               liveKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return liveKey
            }
            return nil
        }()

        // An account-DM row covers only its own thread. The contact it is bound to
        // keeps its chats, settings, favorite, and route.
        let targetFingerprint: String? = isLocationThread
            ? nil
            : (isEligibleNoisePeer && policyKeys.canonicalKey != peerID.id
                ? policyKeys.canonicalKey
                : pinKeyFingerprint)

        var matchingNoiseKeys: Set<Data> = []
        if let resolvedMeshNoiseKey {
            matchingNoiseKeys.insert(resolvedMeshNoiseKey)
        }

        var matchingFavorites: [(noiseKey: Data, relationship: FavoritesPersistenceService.FavoriteRelationship)] = []
        var knownNostrPubkeyHexes: Set<String> = []

        if let targetFingerprint {
            for identity in identityManager.getCryptoIdentitiesByPeerIDPrefix(PeerID(str: String(targetFingerprint.prefix(16))))
            where identity.fingerprint == targetFingerprint
                && identity.publicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                matchingNoiseKeys.insert(identity.publicKey)
            }
            if let fav = FavoritesPersistenceService.shared.favorite(forFingerprint: targetFingerprint) {
                matchingNoiseKeys.insert(fav.noiseKey)
                matchingFavorites.append(fav)
                if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: fav.relationship.peerNostrPublicKey) {
                    knownNostrPubkeyHexes.insert(nostrHex)
                }
            }
            if let route = nostrPeerRouteStore.route(forFingerprint: targetFingerprint) {
                matchingNoiseKeys.insert(route.peerNoisePublicKey)
                if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex) {
                    knownNostrPubkeyHexes.insert(nostrHex)
                }
            }
        }
        if !isLocationThread, let mapped = nostrKeyMapping[peerID],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            knownNostrPubkeyHexes.insert(nostrHex)
        }
        for noiseKey in matchingNoiseKeys {
            if let groupNostrHex = verifiedGroupMemberNostrPubkeyHex(forNoiseKey: noiseKey) {
                knownNostrPubkeyHexes.insert(groupNostrHex)
            }
        }

        var peerIDsToRemove: Set<PeerID> = [peerID]
        for noiseKey in matchingNoiseKeys {
            peerIDsToRemove.insert(PeerID(hexData: noiseKey))
            let shortID = PeerID(publicKey: noiseKey)
            if !peerIdentityCoordinator.hasShortPeerIDCollision(for: shortID, excluding: noiseKey) {
                peerIDsToRemove.insert(shortID)
            }
        }
        for nostrHex in knownNostrPubkeyHexes {
            let accountPeerID = PeerID(nostr_: nostrHex)
            if geoDMGeohashByPeerID[accountPeerID] == nil {
                peerIDsToRemove.insert(accountPeerID)
            }
        }
        for (id, _) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let candidate = handle.routingPeerID
            guard !candidate.isGroup else { continue }
            if candidate == peerID {
                peerIDsToRemove.insert(candidate)
            } else if let targetFingerprint {
                if peerIdentityCoordinator.isMeshOrNoisePeerID(candidate) {
                    let candidatePolicyKeys = peerIdentityCoordinator.conversationPolicyKeys(for: candidate)
                    if candidatePolicyKeys.canonicalKey == targetFingerprint {
                        peerIDsToRemove.insert(candidate)
                    } else if candidate.prefix == .empty,
                              candidate.isShort,
                              targetFingerprint.lowercased().hasPrefix(candidate.id.lowercased()),
                              (matchingNoiseKeys.isEmpty || matchingNoiseKeys.contains {
                                  !peerIdentityCoordinator.hasShortPeerIDCollision(for: candidate, excluding: $0)
                              }) {
                        peerIDsToRemove.insert(candidate)
                    }
                } else if candidate.isGeoDM,
                          geoDMGeohashByPeerID[candidate] == nil,
                          let mapped = nostrKeyMapping[candidate],
                          let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
                          knownNostrPubkeyHexes.contains(nostrHex) {
                    peerIDsToRemove.insert(candidate)
                }
            }
        }

        var keysToClearPrefs: Set<String> = [pinKey, peerID.id, policyKeys.canonicalKey]
        keysToClearPrefs.formUnion(policyKeys.legacyAliasKeys)
        if let targetFingerprint {
            keysToClearPrefs.insert(targetFingerprint)
        }
        for noiseKey in matchingNoiseKeys {
            let stablePeer = PeerID(hexData: noiseKey)
            let noisePolicyKeys = peerIdentityCoordinator.conversationPolicyKeys(for: stablePeer)
            keysToClearPrefs.insert(noisePolicyKeys.canonicalKey)
            keysToClearPrefs.formUnion(noisePolicyKeys.legacyAliasKeys)
        }
        for id in peerIDsToRemove {
            keysToClearPrefs.insert(id.id)
        }
        for key in keysToClearPrefs {
            InboxPinnedChats.unpin(key)
            InboxMutedChats.unmute(key)
        }
        PTTSettings.clearChatAutoListenPolicies(
            forKeys: Array(keysToClearPrefs) + [autoListenPolicyKey(for: peerID)] + autoListenPolicyFallbackKeys(for: peerID)
        )

        if let selected = selectedPrivateChatPeer, peerIDsToRemove.contains(selected) {
            endPrivateChat()
        }

        var deletedIDs: [String] = []
        var plainDeletedIDs: [String] = []
        var deletedThreadMessages: [EncryptedHistoryStore.ThreadTombstone] = []
        var deletedKeys: Set<String> = isLocationThread ? [peerID.id] : [peerID.id, pinKey]
        if let targetFingerprint {
            deletedKeys.insert(targetFingerprint)
        }
        for nostrHex in knownNostrPubkeyHexes {
            deletedKeys.insert(nostrHex)
            deletedKeys.insert(PeerID(nostr_: nostrHex).id)
        }
        var latestTimestamp = Date()
        var allRemovedMessages: [BitchatMessage] = []
        for id in peerIDsToRemove {
            let existingMessages = conversations.conversationsByID[.directPeer(id)]?.messages ?? []
            allRemovedMessages.append(contentsOf: existingMessages)
            let threadID = ScopedReadReceipt.threadID(for: id)
            for msg in existingMessages {
                deletedIDs.append(msg.id)
                if let threadID {
                    deletedThreadMessages.append(.init(threadID: threadID, messageID: msg.id))
                } else {
                    plainDeletedIDs.append(msg.id)
                }
                if msg.timestamp > latestTimestamp {
                    latestTimestamp = msg.timestamp
                }
            }
            deletedKeys.insert(id.id)
            if !isLocationThread, let mappedNostr = nostrKeyMapping[id] {
                deletedKeys.insert(mappedNostr)
                if let normalized = FavoritesPersistenceService.nostrPubkeyHex(from: mappedNostr) {
                    deletedKeys.insert(normalized)
                }
            }
            conversations.removeConversation(.directPeer(id))
            encryptedHistoryStore.setTimer(.off, for: id)
            removeGeoDMGeohash(for: id)
            if !id.isGeoChat {
                removeNostrKeyMapping(for: id)
            }
        }
        if !deletedIDs.isEmpty {
            let removedAliases = Array(peerIDsToRemove)
            _ = messageRouter.markDelivered(deletedIDs, for: removedAliases)
        }
        invalidateEncryptedRemoteMedia(in: allRemovedMessages)
        cleanupLocalBLEMedia(in: allRemovedMessages)
        encryptedHistoryStore.recordDeletedPrivateMessages(
            messageIDs: plainDeletedIDs,
            threadMessages: deletedThreadMessages,
            keys: Array(deletedKeys),
            deletedAt: latestTimestamp
        )
        _ = pruneSentReadReceipts(keeping: conversations.directMessageIDs())

        // Remove any favorite entry and learned Nostr route for this contact so
        // the deleted chat doesn't immediately reappear as an empty row in the
        // inbox. Notify the peer first so they don't keep treating the
        // relationship as mutual.
        for (noiseKey, rel) in matchingFavorites where rel.isFavorite {
            messageRouter.sendFavoriteNotification(to: PeerID(hexData: noiseKey), isFavorite: false)
            FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
        }
        for noiseKey in matchingNoiseKeys {
            privateConversationCoordinator.clearNostrRouteExchangeSent(for: noiseKey)
        }
        let hadNostrRoute = targetFingerprint.flatMap { nostrPeerRouteStore.route(forFingerprint: $0) } != nil
        if let targetFingerprint {
            nostrPeerRouteStore.removeRoute(forFingerprint: targetFingerprint)
        }
        if hadNostrRoute || !matchingFavorites.isEmpty || peerIDsToRemove.contains(where: \.isGeoDM) {
            syncDirectNostrRoutes()
            unifiedPeerService.refreshPeers()
        }

        flushPersistedPrivateHistorySynchronously()
    }

    /// Immediately inserts a standard NIP-17 DM already decrypted by
    /// `bitchatNotificationServiceExtension` when the user taps the notification
    /// or brings the app to the foreground, so the chat displays the sender name
    /// and message without waiting for Nostr relays to reconnect and replay.
    /// `recipientPubkeyHex` is the account identity the extension decrypted it for,
    /// so the relay replay of the same wrap is deduplicated under the same identity.
    func ingestPushDecryptedStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkeyHex: String,
        peerID: PeerID,
        recipientPubkeyHex: String,
        timestamp: Date,
        markAsRead: Bool = true
    ) {
        let normalizedPubkey = senderPubkeyHex.lowercased()
        NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: normalizedPubkey)
        registerNostrKeyMapping(normalizedPubkey, for: peerID)
        let wasAlreadyPresent = conversations.conversationsByID[.directPeer(peerID)]?.containsMessage(withID: messageID) ?? false
        privateConversationCoordinator.handleStandardNIP17Message(
            messageID: messageID,
            content: content,
            senderPubkey: normalizedPubkey,
            convKey: peerID,
            recipientPubkeyHex: recipientPubkeyHex,
            messageTimestamp: timestamp,
            isSelfCopy: false
        )
        if markAsRead {
            if !wasAlreadyPresent && !hasHandledRead(messageID, in: peerID) {
                conversations.recordSessionUnreadAnchor(messageID, for: .directPeer(peerID))
            }
            markPrivateChatRead(peerID)
        } else if !wasAlreadyPresent && !hasHandledRead(messageID, in: peerID) {
            markPrivateChatUnread(peerID, firstUnreadMessageID: messageID)
        }
    }

    /// Immediately inserts a BitChat (`bitchat1:`) DM already authenticated and
    /// decrypted by `bitchatNotificationServiceExtension`, preserving its exact
    /// BitChat wire mode and `embeddedMessageID` so the tapped chat displays the
    /// new message immediately and later relay replay still emits `DELIVERED`
    /// without creating a duplicate bubble.
    @discardableResult
    func ingestPushDecryptedBitChatMessage(
        messageID: String,
        content: String,
        senderPubkeyHex: String,
        peerID: PeerID,
        timestamp: Date,
        isLegacyV2: Bool,
        markAsRead: Bool = true
    ) -> PeerID {
        let normalizedPubkey = senderPubkeyHex.lowercased()
        NostrPeerInteropStore.shared.recordMode(
            isLegacyV2 ? .bitchatLegacyV2 : .bitchatNIP44v2,
            forPubkeyHex: normalizedPubkey
        )
        registerNostrKeyMapping(normalizedPubkey, for: peerID)
        let result = privateConversationCoordinator.ingestPushDecryptedBitChatMessage(
            messageID: messageID,
            content: content,
            senderPubkey: normalizedPubkey,
            convKey: peerID,
            messageTimestamp: timestamp
        )
        let conversationPeerID = result.conversationPeerID
        if markAsRead {
            if result.didInsert && !hasHandledRead(messageID, in: conversationPeerID) {
                conversations.recordSessionUnreadAnchor(messageID, for: .directPeer(conversationPeerID))
            }
            markPrivateChatRead(conversationPeerID)
        } else if result.didInsert && !hasHandledRead(messageID, in: conversationPeerID) {
            markPrivateChatUnread(conversationPeerID, firstUnreadMessageID: messageID)
        }
        return conversationPeerID
    }
}
