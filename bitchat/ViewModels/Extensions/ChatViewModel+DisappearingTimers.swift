//
// ChatViewModel+DisappearingTimers.swift
// bitchat
//

import BitFoundation
import BitLogger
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
            removeDeliveredNotifications(forConversations: linkedAliases)
        }
        messageRouter.refreshOutboxPersistence()
        groupOutboxStore?.refreshPersistence()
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
        guard !messages.isEmpty || !uncommittedPrivateMediaDeletionIDs.isEmpty else { return }

        // Deletions that an earlier cleanup could not commit go again with
        // this one. A row that has come back since is left to its own cleanup.
        uncommittedPrivateMediaDeletionIDs = uncommittedPrivateMediaDeletionIDs.filter {
            conversations.conversationIDs(forMessageID: $0).isEmpty
        }
        var stableIncomingIDs = uncommittedPrivateMediaDeletionIDs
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
            let batch = stableIncomingIDs
            let generation = privateChatClearGeneration
            persistDeletedPrivateMedia(messageIDs: batch.sorted()) { [weak self] committed in
                // A panic wipe in between has already removed every file.
                guard let self, self.privateChatClearGeneration == generation else { return }
                if committed {
                    self.uncommittedPrivateMediaDeletionIDs.subtract(batch)
                } else {
                    // These rows may already be gone, so the receipt ledger is
                    // the only way left to reach their files. Keep the IDs.
                    self.uncommittedPrivateMediaDeletionIDs.formUnion(batch)
                    SecureLogger.error(
                        "Private media deletion was not committed for \(batch.count) message(s); it stays queued for the next cleanup",
                        category: .media
                    )
                }
            }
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

    func invalidateEncryptedRemoteMedia(in messages: [BitchatMessage]) {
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

    func pruneOrphanEncryptedRemoteMedia() {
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

    /// The notification threads that can hold delivered alerts of these
    /// conversations. A redacted alert is matched through its routing peer ID,
    /// and a redacted push alert through the Nostr key of its sender.
    func notificationThreadIdentifiers(
        forConversations peerIDs: some Sequence<PeerID>,
        includingVerification: Bool = true
    ) -> Set<String> {
        var threads = Set<String>()
        // An alert keeps the ID that its chat had when it was posted. Since
        // then the chat can have moved to another ID of the same contact: the
        // short ID, the full Noise key or the account's Nostr ID. These are
        // the IDs that share the chat's timer.
        for peerID in Set(peerIDs.flatMap { linkedDisappearingTimerAliases(for: $0) }) {
            threads.insert(NotificationService.directThreadID(for: peerID.id))
            if includingVerification {
                threads.insert(NotificationService.verificationThreadID(for: peerID))
            }
            if peerID.isGroup {
                threads.insert(NotificationService.groupThreadID(for: peerID))
            } else {
                threads.insert(NotificationService.directThreadID(for: canonicalMuteKey(for: peerID)))
                // A location chat has no other thread. The threads below are
                // those of an account chat, which is another conversation even
                // with the same sender, and every push alert is an account chat's.
                if peerID.isGeoDM, geoDMGeohashByPeerID[peerID] != nil { continue }
                // The push extension groups a favorite's alerts under the full Noise key.
                // A chat can have that key as its ID; favorites are found by the short one.
                let favorite = favoriteRelationship(forPeerID: peerID.toShort())
                if let favorite {
                    let fullPeerID = PeerID(hexData: favorite.peerNoisePublicKey)
                    threads.insert(NotificationService.directThreadID(for: fullPeerID.id))
                }
                // It groups a sender it has no peer ID for under the Nostr key,
                // and a push alert with hidden previews resolves to that thread.
                let nostrKeys = [
                    nostrKeyMapping[peerID],
                    encryptedHistoryStore.nostrKeysDroppedAtLoad[peerID.id],
                    favorite?.peerNostrPublicKey,
                    nostrPeerRouteStore.route(forPeerID: peerID)?.nostrPubkeyHex,
                    // An account message of a verified group member is filed
                    // under the member's Noise key, which finds the binding.
                    // A short ID does not hold that key. Its full-key alias
                    // does, and so does a favorite.
                    (peerID.noiseKey ?? favorite?.peerNoisePublicKey).flatMap {
                        verifiedGroupMemberNostrPubkeyHex(forNoiseKey: $0)
                    }
                ]
                for nostrKey in nostrKeys {
                    if let pubkey = FavoritesPersistenceService.nostrPubkeyHex(from: nostrKey) {
                        threads.insert(NotificationService.pushThreadID(forNostrPubkey: pubkey))
                    }
                }
            }
        }
        return threads
    }

    /// Removes the delivered alerts of conversations that were deleted or set
    /// to RAM-only, so their names and message text leave the lock screen too.
    func removeDeliveredNotifications(forConversations peerIDs: some Sequence<PeerID>) {
        notificationService.removeDeliveredNotifications(
            forThreadIdentifiers: notificationThreadIdentifiers(forConversations: peerIDs)
        )
    }

    /// Keeps delivered alerts within the disappearing timers. An alert does
    /// not name the message it shows, so the two cannot be removed together.
    /// Instead each pass removes the alerts of every timer chat that have been
    /// on screen for the length of its timer, and every alert of a chat that
    /// the pass emptied.
    func removeDeliveredNotificationsPastTimers(now: Date, emptied: Set<PeerID> = []) {
        // A timer covers messages; a verification alert is not one and stays.
        if !emptied.isEmpty {
            // One contact can have messages under more than one ID. An alert
            // does not say which message it shows, so all of them stay while
            // a chat that shares a thread with the emptied one has messages.
            let chatsWithMessages = conversations.conversationsByID.compactMap { id, conversation -> PeerID? in
                guard case .direct(let handle) = id, !conversation.messages.isEmpty else { return nil }
                return handle.routingPeerID
            }
            let threadsInUse = notificationThreadIdentifiers(
                forConversations: chatsWithMessages,
                includingVerification: false
            )
            let emptiedThreads = emptied
                .map { notificationThreadIdentifiers(forConversations: [$0], includingVerification: false) }
                .filter { $0.isDisjoint(with: threadsInUse) }
            if !emptiedThreads.isEmpty {
                notificationService.removeDeliveredNotifications(
                    forThreadIdentifiers: emptiedThreads.reduce(into: []) { $0.formUnion($1) }
                )
            }
        }
        var expiries: [NotificationService.DeliveredAlertExpiry] = []
        for (peerID, timer) in encryptedHistoryStore.timers {
            guard let duration = timer.duration, duration > 0 else { continue }
            expiries.append(NotificationService.DeliveredAlertExpiry(
                threadIdentifiers: notificationThreadIdentifiers(
                    forConversations: [peerID],
                    includingVerification: false
                ),
                deliveredBefore: now.addingTimeInterval(-duration)
            ))
        }
        notificationService.removeDeliveredNotifications(pastTimers: expiries)
    }

    /// Removes the alerts whose messages expired while the app was not running.
    /// Learned routes and group members give the Nostr keys that push alerts
    /// are found by. They can load after the history, so the pass then runs
    /// once more.
    func removeDeliveredNotificationsExpiredBeforeLaunch(now: Date) {
        removeDeliveredNotificationsPastTimers(now: now)
        guard !nostrBindingStoresLoaded else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.waitForNostrBindingStores()
            self.removeDeliveredNotificationsPastTimers(now: Date())
        }
    }

    func pruneAllExpiredPrivateMessages(now: Date = Date()) {
        guard encryptedHistoryStore.activePositiveTimerCount > 0 else {
            scheduleNextExpirationSweep(now: now)
            return
        }
        var allExpired: [BitchatMessage] = []
        var emptied: Set<PeerID> = []
        for (id, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let timer = effectiveDisappearingTimer(for: peerID)
            guard let duration = timer.duration, duration > 0 else { continue }
            let cutoff = now.addingTimeInterval(-duration)
            guard let oldest = conversation.messages.first, oldest.timestamp < cutoff else { continue }
            let expired = conversation.messages.filter { $0.timestamp < cutoff }
            if !expired.isEmpty {
                if expired.count == conversation.messages.count {
                    emptied.insert(peerID)
                }
                conversations.removeMessages(from: id) { $0.timestamp < cutoff }
                allExpired.append(contentsOf: expired)
            }
        }
        if !allExpired.isEmpty {
            invalidateEncryptedRemoteMedia(in: allExpired)
            cleanupLocalBLEMedia(in: allExpired)
            schedulePersistPrivateHistory()
        }
        removeDeliveredNotificationsPastTimers(now: now, emptied: emptied)
        scheduleNextExpirationSweep(now: now)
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
        removeDeliveredNotificationsPastTimers(now: now, emptied: expired.count == existing.count ? [peerID] : [])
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
        let emptied: Set<PeerID> = expired.count == conversation.messages.count ? [peerID] : []
        conversations.removeMessages(from: targetID) { $0.timestamp < cutoff }
        invalidateEncryptedRemoteMedia(in: expired)
        cleanupLocalBLEMedia(in: expired)
        removeDeliveredNotificationsPastTimers(now: now, emptied: emptied)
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
}
