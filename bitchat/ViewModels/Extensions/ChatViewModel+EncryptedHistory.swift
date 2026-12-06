//
// ChatViewModel+EncryptedHistory.swift
// bitchat
//
// Encrypted local private-chat history persistence, disappearing message
// timers, expiration sweeps, and Chats inbox conversation management.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

extension ChatViewModel {

    // MARK: - Encrypted Local History & Disappearing Timers

    func disappearingTimer(for peerID: PeerID) -> DisappearingTimer {
        encryptedHistoryStore.timer(for: peerID)
    }

    func setDisappearingTimer(_ timer: DisappearingTimer, for peerID: PeerID) {
        encryptedHistoryStore.setTimer(timer, for: peerID)
        pruneExpiredPrivateMessages(for: peerID)
        scheduleNextExpirationSweep()
        flushPersistedPrivateHistorySynchronously()
    }

    private func invalidateEncryptedRemoteMedia(in messages: [BitchatMessage]) {
        let descriptors = messages.compactMap {
            EncryptedRemoteMedia.parseMarker(from: $0.content)
        }
        guard !descriptors.isEmpty else { return }

        var survivingHashes = Set<String>()
        for conversation in conversations.conversationsByID.values {
            for existing in conversation.messages {
                if let surviving = EncryptedRemoteMedia.parseMarker(from: existing.content) {
                    survivingHashes.insert(surviving.p.lowercased())
                }
            }
        }

        for descriptor in descriptors where !survivingHashes.contains(descriptor.p.lowercased()) {
            BlossomMediaService.shared.invalidateEncryptedMediaCache(for: descriptor)
        }
    }

    func pruneAllExpiredPrivateMessages(now: Date = Date()) {
        var didRemove = false
        for (id, _) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let timer = encryptedHistoryStore.timer(for: peerID)
            guard let duration = timer.duration, duration > 0 else { continue }
            let cutoff = now.addingTimeInterval(-duration)
            let existing = conversations.conversationsByID[id]?.messages ?? []
            let expired = existing.filter { $0.timestamp < cutoff }
            if !expired.isEmpty {
                conversations.removeMessages(from: id) { $0.timestamp < cutoff }
                invalidateEncryptedRemoteMedia(in: expired)
                didRemove = true
            }
        }
        if didRemove {
            schedulePersistPrivateHistory()
        }
        scheduleNextExpirationSweep(now: now)
    }

    func flushPersistedPrivateHistorySynchronously() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting else { return }
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
            sentReadReceipts: sentReadReceipts,
            withheldReadReceipts: withheldReadReceipts,
            synchronous: true
        )
    }

    func clearPersistedPrivateHistory() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        encryptedHistoryStore.clearPersistedHistory()
        BlossomMediaService.clearEncryptedRemoteMediaCache()
        PushNotificationExtensionBridge.syncPersistPrivateHistory(false)
        if readReceiptsDefaults.object(forKey: "sentReadReceipts") != nil {
            readReceiptsDefaults.removeObject(forKey: "sentReadReceipts")
        }
    }

    private func isLocationGeoDM(_ peerID: PeerID) -> Bool {
        peerID.isGeoDM && geoDMGeohashByPeerID[peerID] != nil
    }

    /// Resolves the SHA-256 Noise fingerprint for a Noise/mesh peer, falling back
    /// to hashing the raw 32-byte 64-hex key when no live session or contact record exists.
    private func resolvedNoiseFingerprint(for peerID: PeerID) -> String? {
        guard peerID.prefix == .empty || peerID.prefix == .noise else { return nil }
        if let fingerprint = getFingerprint(for: peerID) {
            return fingerprint
        }
        guard peerID.isNoiseKeyHex,
              let noiseKey = peerID.noiseKey,
              noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            return nil
        }
        return noiseKey.sha256Fingerprint()
    }

    /// Returns a canonical lowercase 64-hex fingerprint when `pinKey` represents
    /// a Noise fingerprint distinct from `peerID.id`.
    private static func normalizedFingerprintPinKey(_ pinKey: String, for peerID: PeerID) -> String? {
        let normalized = pinKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, normalized != peerID.id.lowercased() else {
            return nil
        }
        let parsed = PeerID(str: normalized)
        guard parsed.prefix == .empty, parsed.isNoiseKeyHex else {
            return nil
        }
        return normalized
    }

    /// Resolves the canonical lowercase Noise fingerprint for inbox unread/delete
    /// operations across live mesh IDs, 64-hex keys, `pinKey`, favorites, routes,
    /// and linked account NIP-17 peers, while isolating location GeoDMs and groups.
    private func resolvedInboxTargetFingerprint(for peerID: PeerID, pinKey: String) -> String? {
        guard !peerID.isGroup, !isLocationGeoDM(peerID) else { return nil }
        if let direct = resolvedNoiseFingerprint(for: peerID)
            ?? Self.normalizedFingerprintPinKey(pinKey, for: peerID) {
            return direct.lowercased()
        }
        if peerID.prefix == .empty, peerID.isShort {
            if let favKey = FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID)?.peerNoisePublicKey {
                return favKey.sha256Fingerprint()
            }
            return nostrPeerRouteStore.route(forPeerID: peerID)?.peerNoisePublicKey.sha256Fingerprint()
        }
        if peerID.isGeoDM,
           let mapped = nostrKeyMapping[peerID],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            let linkedKey = nostrPeerRouteStore.noisePublicKey(forNostrPubkey: nostrHex)
                ?? FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: nostrHex)
            return linkedKey?.sha256Fingerprint()
        }
        return nil
    }

    /// Matches direct Noise conversations belonging to `targetFingerprint`,
    /// including offline 16-hex short IDs and non-favorite 64-hex keys.
    private func isDirectAlias(_ candidate: PeerID, matchingFingerprint targetFingerprint: String) -> Bool {
        guard candidate.prefix == .empty else { return false }
        let normalizedTarget = targetFingerprint.lowercased()
        if let candidateFP = resolvedNoiseFingerprint(for: candidate) {
            return candidateFP.lowercased() == normalizedTarget
        }
        return candidate.isShort && normalizedTarget.hasPrefix(candidate.id.lowercased())
    }

    /// Matches non-geohash account NIP-17 conversations linked to one of
    /// `knownNostrPubkeyHexes` without touching location GeoDMs.
    private func isLinkedAccountAlias(
        _ candidate: PeerID,
        knownNostrPubkeyHexes: Set<String>,
        knownAccountPeerIDs: Set<PeerID>
    ) -> Bool {
        guard !knownNostrPubkeyHexes.isEmpty,
              candidate.isGeoDM,
              !isLocationGeoDM(candidate) else {
            return false
        }
        if let mapped = nostrKeyMapping[candidate],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            return knownNostrPubkeyHexes.contains(nostrHex)
        }
        return knownAccountPeerIDs.contains(candidate)
    }

    /// Collects sibling direct conversation peer IDs in `ConversationStore`
    /// representing the same contact as `peerID`.
    private func inboxAliasPeerIDs(
        for peerID: PeerID,
        targetFingerprint: String?,
        knownNostrPubkeyHexes: Set<String>,
        knownAccountPeerIDs: Set<PeerID>,
        includeSeedPeer: Bool = true,
        includeEmptyDirectAliases: Bool = true,
        includeEmptyStableDirectAliases: Bool = false,
        includeUnresolvedShortPrefix: Bool = true
    ) -> Set<PeerID> {
        var matches: Set<PeerID> = includeSeedPeer ? [peerID] : []
        guard !peerID.isGroup, !isLocationGeoDM(peerID) else {
            return matches
        }
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let candidate = handle.routingPeerID
            guard !candidate.isGroup, candidate != peerID else { continue }
            if let targetFingerprint,
               isDirectAlias(candidate, matchingFingerprint: targetFingerprint) {
                if includeEmptyDirectAliases
                    || !conversation.messages.isEmpty
                    || (includeEmptyStableDirectAliases && candidate.isNoiseKeyHex) {
                    matches.insert(candidate)
                }
            } else if includeUnresolvedShortPrefix,
                      targetFingerprint == nil,
                      peerID.prefix == .empty,
                      peerID.isShort,
                      candidate.prefix == .empty,
                      let candidateFP = resolvedNoiseFingerprint(for: candidate),
                      candidateFP.lowercased().hasPrefix(peerID.id.lowercased()) {
                matches.insert(candidate)
            } else if isLinkedAccountAlias(
                candidate,
                knownNostrPubkeyHexes: knownNostrPubkeyHexes,
                knownAccountPeerIDs: knownAccountPeerIDs
            ) {
                matches.insert(candidate)
            }
        }
        return matches
    }

    /// Resolves the pinned 32-byte Noise public key for a favorited or
    /// Nostr-routed contact matching `fingerprint`.
    private func contactNoiseKey(forFingerprint fingerprint: String) -> Data? {
        if let fav = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint),
           fav.relationship.isFavorite,
           fav.noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return fav.noiseKey
        }
        if let route = nostrPeerRouteStore.route(forFingerprint: fingerprint),
           route.peerNoisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return route.peerNoisePublicKey
        }
        return nil
    }

    func canonicalMuteKey(for peerID: PeerID) -> String {
        resolvedNoiseFingerprint(for: peerID) ?? peerID.id
    }

    func isConversationMuted(for peerID: PeerID, in defaults: UserDefaults = .standard) -> Bool {
        let muted = InboxMutedChats.mutedKeys(in: defaults)
        guard !muted.isEmpty else { return false }
        if muted.contains(peerID.id) {
            return true
        }
        if let fingerprint = resolvedNoiseFingerprint(for: peerID),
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
        if unread {
            // Only flag direct Noise aliases resolved from the peer itself (or
            // its pinKey), preserving any existing empty 64-hex stable Noise
            // alias so disconnecting onto that row keeps its unread badge while
            // linked account threads, empty 16-hex aliases, and offline
            // unauthenticated peers stay untouched.
            let directFP: String?
            if !peerID.isGroup, peerID.prefix == .empty || peerID.prefix == .noise {
                directFP = (resolvedNoiseFingerprint(for: peerID)
                    ?? Self.normalizedFingerprintPinKey(pinKey, for: peerID))?.lowercased()
            } else {
                directFP = nil
            }
            var unreadTargets = directFP.map {
                inboxAliasPeerIDs(
                    for: peerID,
                    targetFingerprint: $0,
                    knownNostrPubkeyHexes: [],
                    knownAccountPeerIDs: [],
                    includeSeedPeer: false,
                    includeEmptyDirectAliases: false,
                    includeEmptyStableDirectAliases: true,
                    includeUnresolvedShortPrefix: false
                )
            } ?? []
            if peerID.prefix == .empty,
               peerID.isShort,
               let directFP,
               let contactKey = contactNoiseKey(forFingerprint: directFP),
               PeerID(publicKey: contactKey) == peerID {
                unreadTargets.insert(PeerID(hexData: contactKey))
            }
            if !peerID.isShort
                || conversations.conversationsByID[.directPeer(peerID)]?.messages.isEmpty == false
                || unreadTargets.isEmpty
                || unifiedPeerService.getPeer(by: peerID)?.noisePublicKey.count != FavoritesPersistenceService.expectedNoiseKeyLength {
                unreadTargets.insert(peerID)
            }
            for target in unreadTargets {
                markPrivateChatUnread(target)
            }
            flushPersistedPrivateHistorySynchronously()
            return
        }
        let targetFingerprint = resolvedInboxTargetFingerprint(for: peerID, pinKey: pinKey)
        var knownNostrPubkeyHexes: Set<String> = []
        if !peerID.isGroup,
           !isLocationGeoDM(peerID),
           let mapped = nostrKeyMapping[peerID],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            knownNostrPubkeyHexes.insert(nostrHex)
        }
        if let targetFingerprint {
            if let rel = FavoritesPersistenceService.shared.favorite(forFingerprint: targetFingerprint)?.relationship,
               let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey) {
                knownNostrPubkeyHexes.insert(nostrHex)
            }
            if let route = nostrPeerRouteStore.route(forFingerprint: targetFingerprint),
               let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex) {
                knownNostrPubkeyHexes.insert(nostrHex)
            }
        }
        let knownAccountPeerIDs = Set(knownNostrPubkeyHexes.map { PeerID(nostr_: $0) })
        let targetPeerIDs = inboxAliasPeerIDs(
            for: peerID,
            targetFingerprint: targetFingerprint,
            knownNostrPubkeyHexes: knownNostrPubkeyHexes,
            knownAccountPeerIDs: knownAccountPeerIDs
        )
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
            encryptedHistoryStore.setTimer(.off, for: peerID)
            flushPersistedPrivateHistorySynchronously()
            return
        }

        let targetFingerprint = resolvedInboxTargetFingerprint(for: peerID, pinKey: pinKey)

        var matchingNoiseKeys: Set<Data> = []
        if (peerID.prefix == .empty || peerID.prefix == .noise),
           peerID.isNoiseKeyHex,
           let directNoiseKey = peerID.noiseKey,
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
        if !isLocationGeoDM(peerID),
           let mapped = nostrKeyMapping[peerID],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            knownNostrPubkeyHexes.insert(nostrHex)
        }

        var peerIDsToRemove: Set<PeerID> = [peerID]
        for noiseKey in matchingNoiseKeys {
            peerIDsToRemove.insert(PeerID(hexData: noiseKey))
            peerIDsToRemove.insert(PeerID(publicKey: noiseKey))
        }
        var knownAccountPeerIDs: Set<PeerID> = []
        for nostrHex in knownNostrPubkeyHexes {
            let accountPeerID = PeerID(nostr_: nostrHex)
            knownAccountPeerIDs.insert(accountPeerID)
            if !isLocationGeoDM(accountPeerID) {
                peerIDsToRemove.insert(accountPeerID)
            }
        }
        peerIDsToRemove.formUnion(
            inboxAliasPeerIDs(
                for: peerID,
                targetFingerprint: targetFingerprint,
                knownNostrPubkeyHexes: knownNostrPubkeyHexes,
                knownAccountPeerIDs: knownAccountPeerIDs
            )
        )

        var keysToClearPrefs: Set<String> = [pinKey, peerID.id, canonicalMuteKey(for: peerID)]
        if let targetFingerprint {
            keysToClearPrefs.insert(targetFingerprint)
        }
        for id in peerIDsToRemove {
            keysToClearPrefs.insert(id.id)
            keysToClearPrefs.insert(canonicalMuteKey(for: id))
            if let fp = resolvedNoiseFingerprint(for: id) {
                keysToClearPrefs.insert(fp)
                keysToClearPrefs.insert(fp.lowercased())
            }
        }
        for key in keysToClearPrefs {
            InboxPinnedChats.unpin(key)
            InboxMutedChats.unmute(key)
        }

        if let selected = selectedPrivateChatPeer, peerIDsToRemove.contains(selected) {
            endPrivateChat()
        }

        var deletedIDs: [String] = []
        var deletedKeys: Set<String> = [peerID.id, pinKey]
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
            for msg in existingMessages {
                deletedIDs.append(msg.id)
                if msg.timestamp > latestTimestamp {
                    latestTimestamp = msg.timestamp
                }
            }
            deletedKeys.insert(id.id)
            if let mappedNostr = nostrKeyMapping[id] {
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
            for messageID in deletedIDs {
                _ = messageRouter.markDelivered(messageID, for: removedAliases)
            }
        }
        invalidateEncryptedRemoteMedia(in: allRemovedMessages)
        encryptedHistoryStore.recordDeletedPrivateMessages(
            messageIDs: deletedIDs,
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
    /// `bitchatNotificationServiceExtension` when the user taps the notification,
    /// so the opened chat displays the sender name and message without waiting for
    /// Nostr relays to reconnect and replay the gift wrap.
    func ingestPushDecryptedStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkeyHex: String,
        peerID: PeerID,
        timestamp: Date
    ) {
        let normalizedPubkey = senderPubkeyHex.lowercased()
        NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: normalizedPubkey)
        registerNostrKeyMapping(normalizedPubkey, for: peerID)
        privateConversationCoordinator.handleStandardNIP17Message(
            messageID: messageID,
            content: content,
            senderPubkey: normalizedPubkey,
            convKey: peerID,
            messageTimestamp: timestamp,
            isSelfCopy: false
        )
        markPrivateChatRead(peerID)
    }

    func pruneExpiredPrivateMessages(for peerID: PeerID, now: Date = Date()) {
        let timer = encryptedHistoryStore.timer(for: peerID)
        guard let duration = timer.duration, duration > 0 else { return }
        let cutoff = now.addingTimeInterval(-duration)
        let existing = conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
        let expired = existing.filter { $0.timestamp < cutoff }
        guard !expired.isEmpty else { return }
        conversations.removeMessages(from: .directPeer(peerID)) { $0.timestamp < cutoff }
        invalidateEncryptedRemoteMedia(in: expired)
    }

    func pruneExpiredIfIncomingDirectChange(_ change: ConversationChange, now: Date = Date()) {
        let targetID: ConversationID
        switch change {
        case .appended(let id, _), .updated(let id, _):
            targetID = id
        default:
            return
        }
        guard case .direct(let handle) = targetID else { return }
        let peerID = handle.routingPeerID
        let timer = encryptedHistoryStore.timer(for: peerID)
        guard let duration = timer.duration, duration > 0 else { return }
        let cutoff = now.addingTimeInterval(-duration)
        guard let conversation = conversations.conversationsByID[targetID] else {
            return
        }
        let expired = conversation.messages.filter { $0.timestamp < cutoff }
        guard !expired.isEmpty else { return }
        conversations.removeMessages(from: targetID) { $0.timestamp < cutoff }
        invalidateEncryptedRemoteMedia(in: expired)
    }

    func scheduleNextExpirationSweep(now: Date = Date()) {
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
        guard !TestEnvironment.isRunningTests, !isPanicResetting else { return }

        var earliestExpiration: Date?
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id,
                  let oldestMessage = conversation.messages.first else { continue }
            let timer = encryptedHistoryStore.timer(for: handle.routingPeerID)
            guard let duration = timer.duration, duration > 0 else { continue }
            // Conversation messages are maintained in non-decreasing timestamp
            // order, so the first message always has the earliest expiration.
            let expiresAt = oldestMessage.timestamp.addingTimeInterval(duration)
            if let current = earliestExpiration {
                if expiresAt < current { earliestExpiration = expiresAt }
            } else {
                earliestExpiration = expiresAt
            }
        }

        guard let earliestExpiration else { return }
        let delaySeconds = max(1.0, min(3_600.0, earliestExpiration.timeIntervalSince(now)))
        expirationSweepTask = Task { @MainActor [weak self] in
            let nanos = UInt64(delaySeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, !self.isPanicResetting else { return }
            self.pruneAllExpiredPrivateMessages()
        }
    }

    func restorePersistedPrivateHistoryIfEnabled() {
        encryptedHistoryStore.onProtectedDataRecovery = { [weak self] snapshot, hadDeferredSave in
            guard let self, !self.isPanicResetting else { return }
            let hadLiveDirectMessages = self.conversations.conversationsByID.contains { id, conv in
                if case .direct = id { return !conv.messages.isEmpty }
                return false
            }
            if let snapshot {
                self.applyRestoredPrivateHistory(snapshot, persistImmediately: true)
            } else if hadDeferredSave || hadLiveDirectMessages {
                self.persistPrivateHistoryImmediately()
            }
        }
        encryptedHistoryStore.loadAsync { [weak self] snapshot in
            guard let self, !self.isPanicResetting else { return }
            let hadDeferredSave = self.encryptedHistoryStore.consumeDeferredSaveDuringLoad()
            if let snapshot {
                self.applyRestoredPrivateHistory(snapshot)
            }
            if hadDeferredSave {
                self.schedulePersistPrivateHistory()
            }
        }
    }

    private func applyRestoredPrivateHistory(
        _ snapshot: EncryptedHistoryStore.Snapshot,
        persistImmediately: Bool = false
    ) {
        let hadPreexistingDirectMessages = conversations.conversationsByID.contains { id, conv in
            if case .direct = id { return !conv.messages.isEmpty }
            return false
        }
        var didConsolidateSelectedPeer = false
        let now = Date()
        isRestoringPersistedHistory = true
        defer {
            isRestoringPersistedHistory = false
            scheduleNextExpirationSweep(now: now)
            if persistImmediately {
                persistPrivateHistoryImmediately()
            } else if hadPreexistingDirectMessages || didConsolidateSelectedPeer {
                schedulePersistPrivateHistory()
            }
        }
        // Restore wire modes and geohash tags BEFORE key mappings so external
        // standard NIP-17 account conversations immediately register direct Nostr routes.
        for (pubkey, rawMode) in snapshot.nostrWireModesByPubkey {
            if let mode = NostrPeerWireMode(rawValue: rawMode),
               NostrPeerInteropStore.shared.mode(forPubkeyHex: pubkey) == nil {
                NostrPeerInteropStore.shared.recordMode(mode, forPubkeyHex: pubkey)
            }
        }
        for (rawPeerID, geohash) in snapshot.geoDMGeohashByPeerID {
            let peerID = PeerID(str: rawPeerID)
            if geoDMGeohashByPeerID[peerID] == nil {
                registerGeoDMGeohash(geohash, for: peerID)
            }
        }
        for (rawPeerID, nostrKey) in snapshot.nostrKeyMapping {
            let peerID = PeerID(str: rawPeerID)
            if nostrKeyMapping[peerID] == nil {
                registerNostrKeyMapping(nostrKey, for: peerID)
            }
        }
        if !snapshot.sentReadReceipts.isEmpty {
            sentReadReceipts.formUnion(snapshot.sentReadReceipts)
        }
        restoreWithheldReadReceipts(snapshot.withheldReadReceipts)
        var restoredUnreadPeers = Set<PeerID>()
        let unreadSet = Set(snapshot.unreadPeerIDs)
        for (rawPeerID, messages) in snapshot.messagesByPeerID where !messages.isEmpty {
            let peerID = PeerID(str: rawPeerID)
            let currentTimer = encryptedHistoryStore.timer(for: peerID)
            guard currentTimer != .ephemeral else { continue }
            let mappedSenderPubkey = snapshot.nostrKeyMapping[rawPeerID] ?? nostrKeyMapping[peerID]
            let retained = EncryptedHistoryStore.filterMessages(messages, timer: currentTimer, now: now)
                .filter { message in
                    !encryptedHistoryStore.isDeletedPrivateMessage(
                        messageID: message.id,
                        peerID: peerID,
                        senderPubkey: mappedSenderPubkey,
                        timestamp: message.timestamp
                    )
                }
            guard !retained.isEmpty else { continue }
            let convID = ConversationID.directPeer(peerID)
            conversations.mergeRestoredPrivateMessages(retained, into: convID)
            if unreadSet.contains(rawPeerID) {
                restoredUnreadPeers.insert(peerID)
            }
        }
        let activeViewedPeer = isAppActive ? selectedPrivateChatPeer : nil
        conversations.mergeRestoredUnreadPeers(restoredUnreadPeers, activeViewedPeerID: activeViewedPeer)

        // If a chat was already open before async history restore finished,
        // fold any authenticated short/stable alias that just loaded from disk.
        if let selectedPeer = selectedPrivateChatPeer {
            if !selectedPeer.isGroup, !selectedPeer.isGeoDM {
                let countBefore = conversations.conversationsByID.count
                _ = consolidatePrivateMessages(for: selectedPeer)
                didConsolidateSelectedPeer = conversations.conversationsByID.count != countBefore
            }
            if isAppActive {
                // Keep the actively open conversation read even if the folded alias
                // contained a recent (< 60s) incoming message without a persisted receipt.
                conversations.markRead(.directPeer(selectedPeer))
            }
        }
    }

    func persistPrivateHistoryImmediately() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting, !isRestoringPersistedHistory else { return }
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
            sentReadReceipts: sentReadReceipts,
            withheldReadReceipts: withheldReadReceipts
        )
    }

    func schedulePersistPrivateHistory() {
        guard !isPanicResetting, !isRestoringPersistedHistory, PrivacyModeSettings.persistPrivateHistory else { return }
        historyPersistTask?.cancel()
        historyPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self, !self.isPanicResetting else { return }
            self.encryptedHistoryStore.save(
                from: self.conversations,
                nostrKeyMapping: self.nostrKeyMapping,
                geoDMGeohashByPeerID: self.geoDMGeohashByPeerID,
                nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
                sentReadReceipts: self.sentReadReceipts,
                withheldReadReceipts: self.withheldReadReceipts
            )
            self.historyPersistTask = nil
        }
    }

    func changeAffectsDirectConversation(_ change: ConversationChange) -> Bool {
        switch change {
        case .statusChanged(let id, _, let status):
            if case .partiallyDelivered = status { return false }
            if case .direct = id { return true }
            return false
        case .appended(let id, _),
             .updated(let id, _),
             .messageRemoved(let id, _),
             .cleared(let id),
             .removed(let id),
             .unreadChanged(let id, _):
            if case .direct = id { return true }
            return false
        case .migrated(let from, let to):
            if case .direct = from { return true }
            if case .direct = to { return true }
            return false
        }
    }
}

extension ConversationStore {
    /// Reconciles decrypted persisted private messages into `id` alongside any
    /// live messages sent or received while initial/locked-screen load was
    /// pending: deduplicates by message ID, maintains timestamp order, and
    /// upgrades delivery status without ever downgrading newer live receipts.
    func mergeRestoredPrivateMessages(_ restoredMessages: [BitchatMessage], into id: ConversationID) {
        guard !restoredMessages.isEmpty else { return }
        _ = appendBatch(restoredMessages, to: id)
        for message in restoredMessages {
            _ = setDeliveryStatus(message.deliveryStatus, forMessageID: message.id, in: id)
        }
    }

    /// Applies restored unread flags without erasing live unread threads or
    /// re-marking the conversation currently open in the foreground as unread.
    func mergeRestoredUnreadPeers(_ restoredUnreadPeerIDs: Set<PeerID>, activeViewedPeerID: PeerID?) {
        for peerID in restoredUnreadPeerIDs where peerID != activeViewedPeerID {
            let convID = ConversationID.directPeer(peerID)
            guard conversationsByID[convID]?.messages.isEmpty == false else { continue }
            markUnread(convID)
        }
    }
}
