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

/// Pre-indexed alias-aware lookup over `EncryptedHistoryStore.timers`.
/// Resolves the strictest disappearing timer configured on a peer ID or any
/// authenticated short (16-hex) / stable Noise-key (64-hex) / fingerprint alias.
struct DisappearingTimerLookup {
    private let timers: [PeerID: DisappearingTimer]
    private let byShortID: [PeerID: DisappearingTimer]
    private let byFingerprint: [String: DisappearingTimer]

    init(
        timers: [PeerID: DisappearingTimer],
        fingerprintForPeer: (PeerID) -> String?,
        fingerprintForNoiseKey: (Data) -> String = { $0.sha256Fingerprint() }
    ) {
        self.timers = timers
        guard !timers.isEmpty else {
            self.byShortID = [:]
            self.byFingerprint = [:]
            return
        }
        var byShort: [PeerID: DisappearingTimer] = [:]
        var byFP: [String: DisappearingTimer] = [:]
        for (timerPeerID, timer) in timers where !timerPeerID.isGroup && !timerPeerID.isGeoDM {
            if let noiseKey = timerPeerID.noiseKey {
                let shortID = timerPeerID.toShort()
                byShort[shortID] = DisappearingTimer.stricter(byShort[shortID] ?? .off, timer)
                let fp = fingerprintForPeer(timerPeerID) ?? fingerprintForNoiseKey(noiseKey)
                byFP[fp] = DisappearingTimer.stricter(byFP[fp] ?? .off, timer)
            } else if let fp = fingerprintForPeer(timerPeerID) {
                byFP[fp] = DisappearingTimer.stricter(byFP[fp] ?? .off, timer)
            }
        }
        self.byShortID = byShort
        self.byFingerprint = byFP
    }

    func timer(
        for peerID: PeerID,
        alternatePeerID: PeerID? = nil,
        fingerprint: String? = nil
    ) -> DisappearingTimer {
        guard !timers.isEmpty else { return .off }
        var result = timers[peerID] ?? .off
        if let alternatePeerID {
            result = DisappearingTimer.stricter(result, timers[alternatePeerID] ?? .off)
        }
        guard !peerID.isGroup, !peerID.isGeoDM else { return result }
        if peerID.isShort, let shortTimer = byShortID[peerID] {
            result = DisappearingTimer.stricter(result, shortTimer)
        }
        if let alternatePeerID, alternatePeerID.isShort, let shortTimer = byShortID[alternatePeerID] {
            result = DisappearingTimer.stricter(result, shortTimer)
        }
        if peerID.noiseKey != nil {
            result = DisappearingTimer.stricter(result, timers[peerID.toShort()] ?? .off)
        }
        if let alternatePeerID, alternatePeerID.noiseKey != nil {
            result = DisappearingTimer.stricter(result, timers[alternatePeerID.toShort()] ?? .off)
        }
        if let fingerprint, let fpTimer = byFingerprint[fingerprint] {
            result = DisappearingTimer.stricter(result, fpTimer)
        }
        return result
    }
}

extension ChatViewModel {

    // MARK: - Encrypted Local History & Disappearing Timers

    func disappearingTimer(for peerID: PeerID) -> DisappearingTimer {
        effectiveDisappearingTimer(for: peerID)
    }

    func makeDisappearingTimerLookup(
        fingerprintForNoiseKey: (Data) -> String = { $0.sha256Fingerprint() }
    ) -> DisappearingTimerLookup {
        DisappearingTimerLookup(
            timers: encryptedHistoryStore.timers,
            fingerprintForPeer: { getFingerprint(for: $0) },
            fingerprintForNoiseKey: fingerprintForNoiseKey
        )
    }

    /// Returns `true` when `peerID` (or any authenticated short/stable alias of
    /// the same contact) is configured as RAM-only (`.ephemeral`).
    func isRAMOnlyConversation(for peerID: PeerID) -> Bool {
        guard !encryptedHistoryStore.timers.isEmpty else {
            return false
        }
        if effectiveDisappearingTimer(for: peerID) == .ephemeral {
            return true
        }
        guard !peerID.isGroup, !peerID.isGeoDM else {
            return false
        }
        let targetFingerprint = getFingerprint(for: peerID) ?? peerID.noiseKey?.sha256Fingerprint()
        return makeDisappearingTimerLookup().timer(for: peerID, fingerprint: targetFingerprint) == .ephemeral
    }

    /// Returns `true` when durable disappearing timers are still loading or
    /// unavailable (fail closed), when the open private/group/Geo-DM chat (or
    /// any authenticated short/stable/fingerprint/linked alias) is RAM-only, or
    /// when any RAM-only conversation holds in-memory messages.
    func hasActiveRAMOnlyConversation() -> Bool {
        if encryptedHistoryStore.hasPendingTimerLoad {
            return true
        }
        guard !encryptedHistoryStore.timers.isEmpty else {
            return false
        }
        let lookup = makeDisappearingTimerLookup()
        if let selected = selectedPrivateChatPeer {
            let fp = (selected.isGroup || selected.isGeoDM)
                ? nil
                : (getFingerprint(for: selected) ?? selected.noiseKey?.sha256Fingerprint())
            if lookup.timer(for: selected, fingerprint: fp) == .ephemeral
                || effectiveDisappearingTimer(for: selected) == .ephemeral {
                return true
            }
        }
        for (id, conversation) in conversations.conversationsByID {
            guard !conversation.messages.isEmpty,
                  case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let fp = (peerID.isGroup || peerID.isGeoDM)
                ? nil
                : (getFingerprint(for: peerID) ?? peerID.noiseKey?.sha256Fingerprint())
            if lookup.timer(for: peerID, fingerprint: fp) == .ephemeral
                || effectiveDisappearingTimer(for: peerID) == .ephemeral {
                return true
            }
        }
        return false
    }

    func setDisappearingTimer(_ timer: DisappearingTimer, for peerID: PeerID) {
        let linkedAliases = linkedDisappearingTimerAliases(for: peerID)
        for alias in linkedAliases where alias != peerID {
            if timer == .off {
                encryptedHistoryStore.setTimer(.off, for: alias)
            } else if encryptedHistoryStore.timer(for: alias) != .off
                        || conversations.conversationsByID[.directPeer(alias)] != nil {
                encryptedHistoryStore.setTimer(timer, for: alias)
            }
        }
        encryptedHistoryStore.setTimer(timer, for: peerID)
        if timer == .ephemeral {
            for alias in linkedAliases {
                let existing = conversations.conversationsByID[.directPeer(alias)]?.messages ?? []
                cleanupLocalBLEMedia(in: existing, forceUnlinkEvenIfInMemory: true)
            }
        }
        messageRouter.refreshOutboxPersistence()
        PushWakeupService.shared.syncExtensionBridgeIfAvailable()
        pruneExpiredPrivateMessages(for: peerID)
        pruneAllExpiredPrivateMessages()
        scheduleNextExpirationSweep()
        flushPersistedPrivateHistorySynchronously()
    }

    private func linkedDisappearingTimerAliases(for peerID: PeerID) -> [PeerID] {
        guard !peerID.isGroup, !(peerID.isGeoDM && geoDMGeohashByPeerID[peerID] != nil) else {
            return [peerID]
        }
        let aliases = peerIdentityCoordinator.peerUnreadAliases(for: peerID)
        var candidates: [PeerID] = [peerID]
        for candidate in [aliases.noiseKeyPeerID, aliases.noiseKeyPeerID?.toShort(), aliases.nostrPeerID].compactMap({ $0 }) {
            if !(candidate.isGeoDM && geoDMGeohashByPeerID[candidate] != nil),
               !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        if aliases.noiseKeyPeerID == nil,
           peerID.isGeoDM,
           let mappedPubkey = nostrKeyMapping[peerID]?.lowercased(),
           let linkedNoiseKey = favoriteNoiseKey(forNostrPubkey: mappedPubkey)
               ?? hybridAccountDMConversationKey(forNostrPubkey: mappedPubkey)?.noiseKey {
            let linkedStable = PeerID(hexData: linkedNoiseKey)
            if peerIdentityCoordinator.peerUnreadAliases(for: linkedStable).nostrPeerID == peerID {
                for candidate in [linkedStable, linkedStable.toShort()] where !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates
    }

    func effectiveDisappearingTimer(for peerID: PeerID) -> DisappearingTimer {
        var effective = encryptedHistoryStore.timer(for: peerID)
        for alias in linkedDisappearingTimerAliases(for: peerID) where alias != peerID {
            effective = DisappearingTimer.stricter(effective, encryptedHistoryStore.timer(for: alias))
        }
        return effective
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
                  effectiveDisappearingTimer(for: handle.routingPeerID) == .ephemeral else {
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
        let targetConversationIDs = targetPeerID.map {
            Set(linkedDisappearingTimerAliases(for: $0).map(ConversationID.directPeer))
        }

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

            let collectUnpersisted = targetConversationIDs?.contains(id) ?? true
            let timer = effectiveDisappearingTimer(for: handle.routingPeerID)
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
    /// (and its linked unconsolidated aliases) is invalidated so live RAM media
    /// in other ephemeral chats stays intact.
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
            let timer = effectiveDisappearingTimer(for: peerID)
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
        completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
        markPrivateHistoryPersisted()
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            geoDMGeohashByPeerID: geoDMGeohashByPeerID,
            nostrWireModesByPubkey: NostrPeerInteropStore.shared.allModes().mapValues(\.rawValue),
            sentReadReceipts: persistedSentReadReceipts,
            withheldReadReceipts: withheldReadReceipts,
            scopedReadReceipts: persistedScopedReadReceipts,
            scopedWithheldReadReceipts: scopedWithheldReadReceipts,
            pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
            effectiveTimer: { self.effectiveDisappearingTimer(for: $0) },
            synchronous: true
        )
    }

    func setLocalMediaWipePreparation(_ preparation: (@MainActor () -> Void)?, id: UUID) {
        if let preparation {
            localMediaWipePreparations[id] = preparation
        } else {
            localMediaWipePreparations.removeValue(forKey: id)
        }
    }

    func prepareForLocalMediaWipe() {
        let preparations = Array(localMediaWipePreparations.values)
        for preparation in preparations {
            preparation()
        }
    }

    func clearPersistedPrivateHistory() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        encryptedHistoryStore.clearPersistedHistory()
        if isStealthMode {
            (meshService as? MeshGroupMessaging)?.discardPendingNostrRouteExchanges()
            privateConversationCoordinator.resetNostrRouteExchangesForStealth(
                learnedRouteNoiseKeys: Array(nostrPeerRouteStore.routes.keys)
            )
            nostrPeerRouteStore.wipe()
            syncDirectNostrRoutes()
        } else {
            nostrPeerRouteStore.clearPersistedData()
        }
        BlossomMediaService.clearEncryptedRemoteMediaCache()
        PublicChatModel.clearPersistedLastViewedMeshTimestamp(in: userDefaults)
        mediaTransferCoordinator.cancelPendingImagePreparation()
        liveVoiceCoordinator.cancelActiveBurstsForMediaWipe()
        prepareForLocalMediaWipe()
        if let localMediaStore = BLEIncomingFileStore.activeForLifecycle {
            VoiceNotePlaybackCoordinator.shared.stopAllForPanic()
            localMediaStore.clearAllMedia()
        }
        PushNotificationExtensionBridge.syncPersistPrivateHistory(false)
        if readReceiptsDefaults.object(forKey: "sentReadReceipts") != nil {
            readReceiptsDefaults.removeObject(forKey: "sentReadReceipts")
        }
    }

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

    func pruneExpiredPrivateMessages(for peerID: PeerID, now: Date = Date()) {
        let timer = effectiveDisappearingTimer(for: peerID)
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
        let timer = effectiveDisappearingTimer(for: peerID)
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
            let timer = effectiveDisappearingTimer(for: handle.routingPeerID)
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
            guard let self, self.isInitialPrivateHistoryRestorePending else { return }
            self.isInitialPrivateHistoryRestorePending = false
            guard !self.isPanicResetting else { return }
            let hadDeferredSave = self.encryptedHistoryStore.consumeDeferredSaveDuringLoad()
            if let snapshot {
                self.applyRestoredPrivateHistory(snapshot)
            } else if !self.encryptedHistoryStore.isLoadUnavailable {
                self.clearPendingDeliveryReceipts()
            }
            if shouldPruneOrphans {
                self.pruneOrphanEncryptedRemoteMedia()
            }
            if hadDeferredSave {
                self.persistPrivateHistoryImmediately()
            }
        }
    }

    private func completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded() {
        guard isInitialPrivateHistoryRestorePending else { return }
        let snapshot = encryptedHistoryStore.completePendingLoadSynchronously()
        guard !encryptedHistoryStore.isLoadUnavailable else { return }
        isInitialPrivateHistoryRestorePending = false
        _ = encryptedHistoryStore.consumeDeferredSaveDuringLoad()
        if let snapshot {
            applyRestoredPrivateHistory(snapshot, scheduleFollowUpSave: false)
        }
    }

    /// Waits for initial cold-launch async stores (processed Nostr event dedup,
    /// encrypted history, group roster, and peer routes) to settle before
    /// evaluating network activation or snapshotting message counts on wakeup.
    var backgroundWakeStoresAreReady: Bool {
        !isInitialPrivateHistoryRestorePending
            && groupStore.isInitialLoadSettled
            && nostrPeerRouteStore.isInitialLoadSettled
    }

    @discardableResult
    func waitForBackgroundWakeStoresReady(timeoutSeconds: TimeInterval = 1.5) async -> Bool {
        await deduplicationService.waitForPersistedNostrEventsLoaded()
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while !backgroundWakeStoresAreReady,
              !Task.isCancelled,
              Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard !Task.isCancelled, backgroundWakeStoresAreReady else { return false }
        syncDirectNostrRoutes()
        return true
    }

    private func applyRestoredPrivateHistory(
        _ snapshot: EncryptedHistoryStore.Snapshot,
        persistImmediately: Bool = false,
        scheduleFollowUpSave: Bool = true
    ) {
        let hadPreexistingDirectMessages = conversations.conversationsByID.contains { id, conv in
            if case .direct = id { return !conv.messages.isEmpty }
            return false
        }
        var didConsolidateSelectedPeer = false
        var didApplyDeferredReceipts = false
        let now = Date()
        isRestoringPersistedHistory = true
        defer {
            isRestoringPersistedHistory = false
            scheduleNextExpirationSweep(now: now)
            if persistImmediately {
                persistPrivateHistoryImmediately()
            } else if scheduleFollowUpSave && (hadPreexistingDirectMessages || didConsolidateSelectedPeer || didApplyDeferredReceipts) {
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
            let currentTimer = effectiveDisappearingTimer(for: peerID)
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

        // Replay any authenticated DELIVERED/READ receipts that arrived before
        // encrypted history finished loading (cold launch or locked-screen wake).
        didApplyDeferredReceipts = replayPendingDeliveryReceiptsAfterHistoryRestore()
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
            sentReadReceipts: persistedSentReadReceipts,
            withheldReadReceipts: withheldReadReceipts,
            scopedReadReceipts: persistedScopedReadReceipts,
            scopedWithheldReadReceipts: scopedWithheldReadReceipts,
            pendingPushHandoffAckIDs: pendingPushHandoffAckIDs,
            effectiveTimer: { self.effectiveDisappearingTimer(for: $0) }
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
                sentReadReceipts: self.persistedSentReadReceipts,
                withheldReadReceipts: self.withheldReadReceipts,
                scopedReadReceipts: self.persistedScopedReadReceipts,
                scopedWithheldReadReceipts: self.scopedWithheldReadReceipts,
                pendingPushHandoffAckIDs: self.pendingPushHandoffAckIDs,
                effectiveTimer: { self.effectiveDisappearingTimer(for: $0) }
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
