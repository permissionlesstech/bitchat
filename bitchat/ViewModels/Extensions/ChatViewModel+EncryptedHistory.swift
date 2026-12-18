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
        if timer == .ephemeral {
            let existing = conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
            cleanupLocalBLEMedia(in: existing, forceUnlinkEvenIfInMemory: true)
        }
        messageRouter.refreshOutboxPersistence()
        PushWakeupService.shared.syncExtensionBridgeIfAvailable()
        pruneExpiredPrivateMessages(for: peerID)
        scheduleNextExpirationSweep()
        flushPersistedPrivateHistorySynchronously()
    }

    func cleanupLocalBLEMedia(
        in messages: [BitchatMessage],
        forceUnlinkEvenIfInMemory: Bool = false
    ) {
        guard !messages.isEmpty else { return }

        var stableIncomingIDs: Set<String> = []
        var legacyIncomingMessages: [BitchatMessage] = []
        for message in messages {
            if !isIncomingPrivateMessage(message) {
                if forceUnlinkEvenIfInMemory || conversations.conversationIDs(forMessageID: message.id).isEmpty {
                    mediaTransferCoordinator.cleanupOutgoingLocalFile(forMessage: message)
                }
            } else if PrivateMediaMessageIdentity.isStableID(message.id) {
                if forceUnlinkEvenIfInMemory || conversations.conversationIDs(forMessageID: message.id).isEmpty {
                    stableIncomingIDs.insert(message.id)
                }
            } else {
                legacyIncomingMessages.append(message)
            }
        }
        if !stableIncomingIDs.isEmpty {
            persistDeletedPrivateMedia(messageIDs: Array(stableIncomingIDs).sorted()) { _ in }
        }
        if !legacyIncomingMessages.isEmpty {
            cleanupLegacyIncomingMediaPayloads(for: legacyIncomingMessages)
        }
    }

    func cleanupUnpersistedEphemeralBLEMedia() {
        var ephemeralMessages: [BitchatMessage] = []
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id,
                  encryptedHistoryStore.timer(for: handle.routingPeerID) == .ephemeral else {
                continue
            }
            ephemeralMessages.append(contentsOf: conversation.messages)
        }
        cleanupLocalBLEMedia(in: ephemeralMessages, forceUnlinkEvenIfInMemory: true)
    }

    private func invalidateEncryptedRemoteMedia(in messages: [BitchatMessage]) {
        let descriptors = messages.compactMap {
            EncryptedRemoteMedia.parseMarker(from: $0.content)
        }
        guard !descriptors.isEmpty else { return }

        var survivingCacheKeys = Set<String>()
        for conversation in conversations.conversationsByID.values {
            for existing in conversation.messages {
                if let surviving = EncryptedRemoteMedia.parseMarker(from: existing.content),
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

    private func collectEncryptedRemoteMediaPartition(
        targetPeerID: PeerID?,
        now: Date
    ) -> (
        persistingDescriptors: [EncryptedRemoteMediaDescriptor],
        unpersistedCandidates: [EncryptedRemoteMediaDescriptor]
    ) {
        var persistingDescriptors: [EncryptedRemoteMediaDescriptor] = []
        var unpersistedCandidates: [EncryptedRemoteMediaDescriptor] = []
        let targetConversationID = targetPeerID.map { ConversationID.directPeer($0) }

        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            // Fast pre-scan: skip conversations with zero encrypted media markers
            // without calling `filterMessages` or allocating per-thread ID sets.
            var mediaEntries: [(index: Int, messageID: String, descriptor: EncryptedRemoteMediaDescriptor)] = []
            for (index, message) in conversation.messages.enumerated() {
                if let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content) {
                    mediaEntries.append((index, message.id, descriptor))
                }
            }
            guard !mediaEntries.isEmpty else { continue }

            let collectUnpersisted = targetConversationID == nil || id == targetConversationID
            let timer = encryptedHistoryStore.timer(for: handle.routingPeerID)
            if timer == .ephemeral {
                if collectUnpersisted {
                    for entry in mediaEntries {
                        unpersistedCandidates.append(entry.descriptor)
                    }
                }
                continue
            }

            if timer == .off {
                let overflow = max(0, conversation.messages.count - EncryptedHistoryStore.maxMessagesPerConversation)
                for entry in mediaEntries {
                    if entry.index >= overflow {
                        persistingDescriptors.append(entry.descriptor)
                    } else if collectUnpersisted {
                        unpersistedCandidates.append(entry.descriptor)
                    }
                }
                continue
            }

            let retained = EncryptedHistoryStore.filterMessages(conversation.messages, timer: timer, now: now)
            let persistedMessages = retained.count > EncryptedHistoryStore.maxMessagesPerConversation
                ? Array(retained.suffix(EncryptedHistoryStore.maxMessagesPerConversation))
                : retained
            let persistedIDs = Set(persistedMessages.map(\.id))
            for entry in mediaEntries {
                if persistedIDs.contains(entry.messageID) {
                    persistingDescriptors.append(entry.descriptor)
                } else if collectUnpersisted {
                    unpersistedCandidates.append(entry.descriptor)
                }
            }
        }
        return (persistingDescriptors, unpersistedCandidates)
    }

    private func invalidateUnpersistedRemoteMediaCandidates(
        unpersistedCandidates: [EncryptedRemoteMediaDescriptor],
        persistingDescriptors: [EncryptedRemoteMediaDescriptor]
    ) {
        guard !unpersistedCandidates.isEmpty else { return }
        var persistingFileNames = Set<String>()
        var persistingCacheKeys = Set<String>()
        for descriptor in persistingDescriptors {
            if let fileName = BlossomMediaService.decryptedCacheFileName(for: descriptor) {
                persistingFileNames.insert(fileName)
            }
            if let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor) {
                persistingCacheKeys.insert(cacheKey)
            }
        }

        var invalidatedFileNames = Set<String>()
        for descriptor in unpersistedCandidates {
            guard let fileName = BlossomMediaService.decryptedCacheFileName(for: descriptor),
                  let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor),
                  !persistingFileNames.contains(fileName),
                  invalidatedFileNames.insert(fileName).inserted else {
                continue
            }
            if persistingCacheKeys.contains(cacheKey) {
                BlossomMediaService.removeCachedDecryptedFileOnly(for: descriptor)
            } else {
                BlossomMediaService.shared.invalidateEncryptedMediaCache(for: descriptor)
            }
        }
    }

    /// Invalidates cached Blossom media belonging to ephemeral or already-expired
    /// direct chats that will not be persisted across app termination. When
    /// `targetPeerID` is provided, only unpersisted media from that conversation
    /// is invalidated so live RAM media in other ephemeral chats stays intact.
    func invalidateUnpersistedEncryptedRemoteMedia(for targetPeerID: PeerID? = nil, now: Date = Date()) {
        let partition = collectEncryptedRemoteMediaPartition(targetPeerID: targetPeerID, now: now)
        invalidateUnpersistedRemoteMediaCandidates(
            unpersistedCandidates: partition.unpersistedCandidates,
            persistingDescriptors: partition.persistingDescriptors
        )
    }

    private func pruneOrphanEncryptedRemoteMedia() {
        guard !TestEnvironment.isRunningTests || BlossomMediaCacheTestScope.directoryOverride != nil else {
            return
        }
        let partition = collectEncryptedRemoteMediaPartition(targetPeerID: nil, now: Date())
        invalidateUnpersistedRemoteMediaCandidates(
            unpersistedCandidates: partition.unpersistedCandidates,
            persistingDescriptors: partition.persistingDescriptors
        )
        BlossomMediaService.pruneEncryptedRemoteMediaCache(
            retaining: partition.persistingDescriptors
        )
    }

    func pruneAllExpiredPrivateMessages(now: Date = Date()) {
        guard encryptedHistoryStore.activePositiveTimerCount > 0 else {
            scheduleNextExpirationSweep(now: now)
            return
        }
        var allExpired: [BitchatMessage] = []
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let timer = encryptedHistoryStore.timer(for: peerID)
            guard let duration = timer.duration, duration > 0 else { continue }
            let cutoff = now.addingTimeInterval(-duration)
            guard let oldest = conversation.messages.first, oldest.timestamp < cutoff else { continue }
            let expired = conversation.messages.filter { $0.timestamp < cutoff }
            if !expired.isEmpty {
                conversations.removeMessages(from: id) { $0.timestamp < cutoff }
                allExpired.append(contentsOf: expired)
            }
        }
        if !allExpired.isEmpty {
            invalidateEncryptedRemoteMedia(in: allExpired)
            cleanupLocalBLEMedia(in: allExpired)
            schedulePersistPrivateHistory()
        }
        scheduleNextExpirationSweep(now: now)
    }

    func flushPersistedPrivateHistorySynchronously() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting else { return }
        markPrivateHistoryPersisted()
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
            sentReadReceipts: sentReadReceipts,
            withheldReadReceipts: withheldReadReceipts,
            scopedReadReceipts: scopedReadReceipts,
            scopedWithheldReadReceipts: scopedWithheldReadReceipts,
            pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
            synchronous: true
        )
    }

    func clearPersistedPrivateHistory() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        encryptedHistoryStore.clearPersistedHistory()
        BlossomMediaService.clearEncryptedRemoteMediaCache()
        PublicChatModel.clearPersistedLastViewedMeshTimestamp(in: userDefaults)
        if !TestEnvironment.isRunningTests {
            BLEIncomingFileStore.shared.purgeManagedMediaForPrivacyMode()
        }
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
            cleanupLocalBLEMedia(in: groupMessages)
            encryptedHistoryStore.setTimer(.off, for: peerID)
            PTTSettings.clearChatAutoListenPolicies(
                forKeys: [autoListenPolicyKey(for: peerID), pinKey, peerID.id] + autoListenPolicyFallbackKeys(for: peerID)
            )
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
        PTTSettings.clearChatAutoListenPolicies(
            forKeys: Array(keysToClearPrefs) + [autoListenPolicyKey(for: peerID)] + autoListenPolicyFallbackKeys(for: peerID)
        )

        if let selected = selectedPrivateChatPeer, peerIDsToRemove.contains(selected) {
            endPrivateChat()
        }

        var deletedIDs: [String] = []
        var plainDeletedIDs: [String] = []
        var deletedThreadMessages: [EncryptedHistoryStore.ThreadTombstone] = []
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

    func pruneExpiredPrivateMessages(for peerID: PeerID, now: Date = Date()) {
        let timer = encryptedHistoryStore.timer(for: peerID)
        if timer == .ephemeral {
            invalidateUnpersistedEncryptedRemoteMedia(for: peerID, now: now)
            return
        }
        guard let duration = timer.duration, duration > 0 else { return }
        let cutoff = now.addingTimeInterval(-duration)
        let existing = conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
        let expired = existing.filter { $0.timestamp < cutoff }
        guard !expired.isEmpty else { return }
        conversations.removeMessages(from: .directPeer(peerID)) { $0.timestamp < cutoff }
        invalidateEncryptedRemoteMedia(in: expired)
        cleanupLocalBLEMedia(in: expired)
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
        guard let conversation = conversations.conversationsByID[targetID],
              let oldest = conversation.messages.first,
              oldest.timestamp < cutoff else {
            return
        }
        let expired = conversation.messages.filter { $0.timestamp < cutoff }
        guard !expired.isEmpty else { return }
        conversations.removeMessages(from: targetID) { $0.timestamp < cutoff }
        invalidateEncryptedRemoteMedia(in: expired)
        cleanupLocalBLEMedia(in: expired)
    }

    func scheduleNextExpirationSweep(now: Date = Date()) {
        expirationSweepTask?.cancel()
        expirationSweepTask = nil
        guard !TestEnvironment.isRunningTests,
              !isPanicResetting,
              encryptedHistoryStore.activePositiveTimerCount > 0 else { return }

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
            if !self.encryptedHistoryStore.isLoadUnavailable {
                self.pruneOrphanEncryptedRemoteMedia()
            }
        }
        isInitialPrivateHistoryRestorePending = true
        encryptedHistoryStore.loadAsyncWithOutcome { [weak self] snapshot, shouldPruneOrphans in
            guard let self else { return }
            defer { self.isInitialPrivateHistoryRestorePending = false }
            guard !self.isPanicResetting else { return }
            let hadDeferredSave = self.encryptedHistoryStore.consumeDeferredSaveDuringLoad()
            if let snapshot {
                self.applyRestoredPrivateHistory(snapshot)
            }
            if shouldPruneOrphans {
                self.pruneOrphanEncryptedRemoteMedia()
            }
            if hadDeferredSave {
                self.schedulePersistPrivateHistory()
            }
        }
    }

    /// Waits for initial cold-launch async stores (processed Nostr event dedup,
    /// encrypted history, group roster, and peer routes) to settle before
    /// evaluating network activation or snapshotting message counts on wakeup.
    func waitForBackgroundWakeStoresReady(timeoutSeconds: TimeInterval = 1.5) async {
        await deduplicationService.waitForPersistedNostrEventsLoaded()
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while (isInitialPrivateHistoryRestorePending
               || !groupStore.isInitialLoadSettled
               || !nostrPeerRouteStore.isInitialLoadSettled),
              !Task.isCancelled,
              Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard !Task.isCancelled else { return }
        syncDirectNostrRoutes()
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
        var needsDirectRouteSync = false
        for (rawPeerID, geohash) in snapshot.geoDMGeohashByPeerID {
            let peerID = PeerID(str: rawPeerID)
            if geoDMGeohashByPeerID[peerID] == nil {
                registerGeoDMGeohash(geohash, for: peerID, syncRoutes: false)
                needsDirectRouteSync = true
            }
        }
        for (rawPeerID, nostrKey) in snapshot.nostrKeyMapping {
            let peerID = PeerID(str: rawPeerID)
            if nostrKeyMapping[peerID] == nil {
                registerNostrKeyMapping(nostrKey, for: peerID, syncRoutes: false)
                needsDirectRouteSync = true
            }
        }
        if needsDirectRouteSync {
            syncDirectNostrRoutes()
        }
        if !snapshot.sentReadReceipts.isEmpty {
            sentReadReceipts.formUnion(snapshot.sentReadReceipts)
        }
        restoreWithheldReadReceipts(snapshot.withheldReadReceipts)
        restoreScopedReadReceipts(snapshot.scopedReadReceipts, withheld: snapshot.scopedWithheldReadReceipts)
        var restoredUnreadPeers = Set<PeerID>()
        var restoredFirstUnreadByPeer: [PeerID: String] = [:]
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
                if let firstUnreadID = snapshot.firstUnreadMessageIDByPeerID[rawPeerID] {
                    restoredFirstUnreadByPeer[peerID] = firstUnreadID
                }
            }
        }
        if !snapshot.pendingPushHandoffAckIDs.isEmpty {
            restorePendingPushHandoffAcks(snapshot.pendingPushHandoffAckIDs) { id in
                conversations.directPeerID(forMessageID: id) != nil
            }
        }
        let activeViewedPeer = isAppActive ? selectedPrivateChatPeer : nil
        conversations.mergeRestoredUnreadPeers(
            restoredUnreadPeers,
            firstUnreadByPeerID: restoredFirstUnreadByPeer,
            activeViewedPeerID: activeViewedPeer
        )

        // If a chat was already open before async history restore finished,
        // fold any authenticated short/stable alias that just loaded from disk.
        if let selectedPeer = selectedPrivateChatPeer {
            if let restoredAnchorID = restoredFirstUnreadByPeer[selectedPeer] {
                conversations.recordSessionUnreadAnchor(restoredAnchorID, for: .directPeer(selectedPeer))
            }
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
            // Re-land the open private timeline now that disk history (and any
            // restored unread boundary) has merged behind it.
            conversations.requestPrivateLanding()
        }
    }

    func persistPrivateHistoryImmediately() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting, !isRestoringPersistedHistory else { return }
        markPrivateHistoryPersisted()
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
            sentReadReceipts: sentReadReceipts,
            withheldReadReceipts: withheldReadReceipts,
            scopedReadReceipts: scopedReadReceipts,
            scopedWithheldReadReceipts: scopedWithheldReadReceipts,
            pendingPushHandoffAckIDs: pendingPushHandoffAckIDs
        )
    }

    func schedulePersistPrivateHistory() {
        guard !isPanicResetting,
              !isRestoringPersistedHistory else { return }
        markPrivateHistoryDirty()
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) else { return }
        historyPersistTask?.cancel()
        historyPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self, !self.isPanicResetting else { return }
            self.markPrivateHistoryPersisted()
            self.encryptedHistoryStore.save(
                from: self.conversations,
                nostrKeyMapping: self.nostrKeyMapping,
                geoDMGeohashByPeerID: self.geoDMGeohashByPeerID,
                nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
                sentReadReceipts: self.sentReadReceipts,
                withheldReadReceipts: self.withheldReadReceipts,
                scopedReadReceipts: self.scopedReadReceipts,
                scopedWithheldReadReceipts: self.scopedWithheldReadReceipts,
                pendingPushHandoffAckIDs: self.pendingPushHandoffAckIDs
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
    func mergeRestoredUnreadPeers(
        _ restoredUnreadPeerIDs: Set<PeerID>,
        firstUnreadByPeerID: [PeerID: String] = [:],
        activeViewedPeerID: PeerID?
    ) {
        for peerID in restoredUnreadPeerIDs where peerID != activeViewedPeerID {
            let convID = ConversationID.directPeer(peerID)
            guard conversationsByID[convID]?.messages.isEmpty == false else { continue }
            markUnread(convID, firstUnreadMessageID: firstUnreadByPeerID[peerID])
        }
    }
}
