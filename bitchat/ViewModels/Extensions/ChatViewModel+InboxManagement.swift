//
// ChatViewModel+InboxManagement.swift
// bitchat
//

import BitFoundation
import Foundation

extension ChatViewModel {
    func canonicalMuteKey(for peerID: PeerID) -> String {
        if peerID.isGroup {
            return peerID.id
        }
        return getFingerprint(for: peerID) ?? peerID.noiseKey?.sha256Fingerprint() ?? peerID.id
    }

    func isConversationMuted(for peerID: PeerID, in defaults: UserDefaults = .standard) -> Bool {
        let muted = InboxMutedChats.mutedKeys(in: defaults)
        guard !muted.isEmpty else { return false }
        if muted.contains(peerID.id) {
            return true
        }
        if !peerID.isGroup,
           let fingerprint = getFingerprint(for: peerID) ?? peerID.noiseKey?.sha256Fingerprint(),
           muted.contains(fingerprint) {
            return true
        }
        return false
    }

    /// Toggles notification/audio mute using `canonicalMuteKey(for:)` while
    /// migrating/clearing any legacy raw-ID mute entry so existing users can
    /// always unmute offline non-favorite conversations.
    @discardableResult
    func toggleConversationMute(for peerID: PeerID, in defaults: UserDefaults = .standard) -> Bool {
        let canonicalKey = canonicalMuteKey(for: peerID)
        var aliasKeys: Set<String> = [peerID.id]
        if !peerID.isGroup {
            if let fp = getFingerprint(for: peerID) {
                aliasKeys.insert(fp)
            }
            if let noiseFP = peerID.noiseKey?.sha256Fingerprint() {
                aliasKeys.insert(noiseFP)
            }
        }
        aliasKeys.remove(canonicalKey)

        let muted = InboxMutedChats.mutedKeys(in: defaults)
        let wasMuted = muted.contains(canonicalKey) || !muted.isDisjoint(with: aliasKeys)
        if wasMuted {
            InboxMutedChats.unmute(canonicalKey, in: defaults)
            for alias in aliasKeys {
                InboxMutedChats.unmute(alias, in: defaults)
            }
            return false
        }
        InboxMutedChats.toggle(canonicalKey, in: defaults)
        return true
    }

    func setInboxConversationUnread(_ unread: Bool, for peerID: PeerID, pinKey: String) {
        completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
        if unread {
            // Flag a single conversation ID so the Chats unread badge stays at 1.
            // Ignore expired-only threads awaiting cleanup. Prefer persistable
            // history over ephemeral-only threads, and fall back to the
            // canonical 64-hex Noise ID for an empty short-ID row so the badge
            // survives disconnect.
            let targetPeerID: PeerID
            if peerID.isGroup {
                targetPeerID = peerID
            } else {
                let now = Date()
                func threadState(_ candidate: PeerID) -> (persistable: Bool, ephemeral: Bool) {
                    guard let last = conversations.conversationsByID[.directPeer(candidate)]?.messages.last else {
                        return (false, false)
                    }
                    let timer = encryptedHistoryStore.timer(for: candidate)
                    if timer == .ephemeral {
                        return (false, true)
                    }
                    return (!EncryptedHistoryStore.filterMessages([last], timer: timer, now: now).isEmpty, false)
                }
                let own = threadState(peerID)
                if own.persistable || own.ephemeral {
                    targetPeerID = peerID
                } else {
                    let aliases = peerIdentityCoordinator.peerUnreadAliases(for: peerID)
                    let candidateAliases = [
                        aliases.noiseKeyPeerID,
                        aliases.noiseKeyPeerID?.toShort(),
                        aliases.nostrPeerID
                    ].compactMap { $0 }.filter { $0 != peerID }
                    if let persistableAlias = candidateAliases.first(where: { threadState($0).persistable }) {
                        targetPeerID = persistableAlias
                    } else if let ephemeralAlias = candidateAliases.first(where: { threadState($0).ephemeral }) {
                        targetPeerID = ephemeralAlias
                    } else if peerID.prefix == .empty,
                              peerID.isShort,
                              let stableAlias = aliases.noiseKeyPeerID {
                        targetPeerID = stableAlias
                    } else {
                        targetPeerID = peerID
                    }
                }
            }
            markPrivateChatUnread(targetPeerID)
            flushPersistedPrivateHistorySynchronously()
            return
        }

        var targetPeerIDs: Set<PeerID> = [peerID]
        if !peerID.isGroup {
            let aliases = peerIdentityCoordinator.peerUnreadAliases(for: peerID)
            if let noiseKeyPeerID = aliases.noiseKeyPeerID {
                targetPeerIDs.insert(noiseKeyPeerID)
                targetPeerIDs.insert(noiseKeyPeerID.toShort())
            }
            if let nostrPeerID = aliases.nostrPeerID {
                targetPeerIDs.insert(nostrPeerID)
            }
            if let targetFingerprint = getFingerprint(for: peerID) ?? (pinKey != peerID.id ? pinKey : nil) {
                for (id, _) in conversations.conversationsByID {
                    guard case .direct(let handle) = id else { continue }
                    let candidate = handle.routingPeerID
                    if getFingerprint(for: candidate) == targetFingerprint {
                        targetPeerIDs.insert(candidate)
                    }
                }
            }
        }
        for target in targetPeerIDs {
            markPrivateChatRead(target)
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
        // Delete and tombstone this thread by its own conversation key only.
        let isLocationThread = peerID.isGeoDM && geoDMGeohashByPeerID[peerID] != nil
        let targetFingerprint: String? = isLocationThread ? nil : (
            getFingerprint(for: peerID)
            ?? peerID.noiseKey?.sha256Fingerprint()
            ?? (pinKey != peerID.id ? pinKey : nil)
            ?? (peerID.isShort ? FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID)?.peerNoisePublicKey.sha256Fingerprint() : nil)
            ?? nostrPeerRouteStore.route(forPeerID: peerID)?.peerNoisePublicKey.sha256Fingerprint()
        )

        var matchingNoiseKeys: Set<Data> = []
        if let directNoiseKey = peerID.noiseKey,
           directNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            matchingNoiseKeys.insert(directNoiseKey)
        }

        var matchingFavorites: [(noiseKey: Data, relationship: FavoritesPersistenceService.FavoriteRelationship)] = []
        var knownNostrPubkeyHexes: Set<String> = []

        if let targetFingerprint {
            for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
            where noiseKey.sha256Fingerprint() == targetFingerprint {
                matchingNoiseKeys.insert(noiseKey)
                matchingFavorites.append((noiseKey, rel))
                if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey) {
                    knownNostrPubkeyHexes.insert(nostrHex)
                }
            }
            for (noiseKey, route) in nostrPeerRouteStore.routes
            where noiseKey.sha256Fingerprint() == targetFingerprint {
                matchingNoiseKeys.insert(noiseKey)
                if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex) {
                    knownNostrPubkeyHexes.insert(nostrHex)
                }
            }
        }
        if !isLocationThread, let mapped = nostrKeyMapping[peerID],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            knownNostrPubkeyHexes.insert(nostrHex)
        }

        var peerIDsToRemove: Set<PeerID> = [peerID]
        for noiseKey in matchingNoiseKeys {
            peerIDsToRemove.insert(PeerID(hexData: noiseKey))
            peerIDsToRemove.insert(PeerID(publicKey: noiseKey))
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
                let candidateFP = getFingerprint(for: candidate) ?? candidate.noiseKey?.sha256Fingerprint()
                if candidateFP == targetFingerprint {
                    peerIDsToRemove.insert(candidate)
                } else if candidate.isShort && targetFingerprint.lowercased().hasPrefix(candidate.id.lowercased()) {
                    peerIDsToRemove.insert(candidate)
                } else if candidate.isGeoDM,
                          geoDMGeohashByPeerID[candidate] == nil,
                          let mapped = nostrKeyMapping[candidate],
                          let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
                          knownNostrPubkeyHexes.contains(nostrHex) {
                    peerIDsToRemove.insert(candidate)
                }
            }
        }

        var keysToClearPrefs: Set<String> = [pinKey, peerID.id, canonicalMuteKey(for: peerID)]
        if let targetFingerprint {
            keysToClearPrefs.insert(targetFingerprint)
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
