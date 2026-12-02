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
        for msg in messages {
            if let descriptor = EncryptedRemoteMedia.parseMarker(from: msg.content) {
                BlossomMediaService.shared.invalidateEncryptedMediaCache(for: descriptor)
            }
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
                invalidateEncryptedRemoteMedia(in: expired)
                conversations.removeMessages(from: id) { $0.timestamp < cutoff }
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
    /// removes all matching direct conversation history, timer, pin, and
    /// favorite entry (for 1:1 DMs), then flushes encrypted history to disk.
    func deleteInboxConversation(peerID: PeerID, pinKey: String, isGroup: Bool) {
        InboxPinnedChats.unpin(pinKey)
        InboxMutedChats.unmute(pinKey)

        if isGroup {
            let groupMessages = conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
            invalidateEncryptedRemoteMedia(in: groupMessages)
            _ = groupCoordinator.leaveGroup(peerID: peerID)
            encryptedHistoryStore.setTimer(.off, for: peerID)
            flushPersistedPrivateHistorySynchronously()
            return
        }

        let targetFingerprint = getFingerprint(for: peerID) ?? (pinKey != peerID.id ? pinKey : nil)
        var peerIDsToRemove: Set<PeerID> = [peerID]
        for (id, _) in conversations.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let candidate = handle.routingPeerID
            if candidate == peerID {
                peerIDsToRemove.insert(candidate)
            } else if let targetFingerprint, getFingerprint(for: candidate) == targetFingerprint {
                peerIDsToRemove.insert(candidate)
            }
        }

        if let selected = selectedPrivateChatPeer, peerIDsToRemove.contains(selected) {
            endPrivateChat()
        }

        var deletedIDs: [String] = []
        var deletedKeys: [String] = [peerID.id, pinKey]
        var latestTimestamp = Date()
        for id in peerIDsToRemove {
            let existingMessages = conversations.conversationsByID[.directPeer(id)]?.messages ?? []
            invalidateEncryptedRemoteMedia(in: existingMessages)
            for msg in existingMessages {
                deletedIDs.append(msg.id)
                if msg.timestamp > latestTimestamp {
                    latestTimestamp = msg.timestamp
                }
            }
            deletedKeys.append(id.id)
            if let mappedNostr = nostrKeyMapping[id] {
                deletedKeys.append(mappedNostr)
            }
            conversations.removeConversation(.directPeer(id))
            encryptedHistoryStore.setTimer(.off, for: id)
            removeGeoDMGeohash(for: id)
        }
        encryptedHistoryStore.recordDeletedPrivateMessages(
            messageIDs: deletedIDs,
            keys: deletedKeys,
            deletedAt: latestTimestamp
        )
        _ = pruneSentReadReceipts(keeping: conversations.directMessageIDs())

        // Remove any favorite entry for this contact so the deleted chat
        // doesn't immediately reappear as an empty favorite row in the inbox.
        // Notify the peer first so they don't keep treating the relationship
        // as mutual.
        if let targetFingerprint {
            for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
            where noiseKey.sha256Fingerprint() == targetFingerprint {
                if rel.isFavorite {
                    messageRouter.sendFavoriteNotification(to: PeerID(hexData: noiseKey), isFavorite: false)
                    FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
                }
            }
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
        invalidateEncryptedRemoteMedia(in: expired)
        conversations.removeMessages(from: .directPeer(peerID)) { $0.timestamp < cutoff }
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
              conversation.messages.contains(where: { $0.timestamp < cutoff }) else {
            return
        }
        conversations.removeMessages(from: targetID) { $0.timestamp < cutoff }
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

    private func applyRestoredPrivateHistory(_ snapshot: EncryptedHistoryStore.Snapshot) {
        let hadPreexistingDirectMessages = conversations.conversationsByID.contains { id, conv in
            if case .direct = id { return !conv.messages.isEmpty }
            return false
        }
        var didConsolidateSelectedPeer = false
        isRestoringPersistedHistory = true
        defer {
            isRestoringPersistedHistory = false
            scheduleNextExpirationSweep()
            if hadPreexistingDirectMessages || didConsolidateSelectedPeer {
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
        let unreadSet = Set(snapshot.unreadPeerIDs)
        for (rawPeerID, messages) in snapshot.messagesByPeerID where !messages.isEmpty {
            let peerID = PeerID(str: rawPeerID)
            let convID = ConversationID.directPeer(peerID)
            _ = conversations.appendBatch(messages, to: convID)
            if unreadSet.contains(rawPeerID) {
                conversations.markUnread(convID)
            }
        }
        // If a chat was already open before async history restore finished,
        // fold any authenticated short/stable alias that just loaded from disk.
        if let selectedPeer = selectedPrivateChatPeer, !selectedPeer.isGroup, !selectedPeer.isGeoDM {
            let countBefore = conversations.conversationsByID.count
            _ = consolidatePrivateMessages(for: selectedPeer)
            didConsolidateSelectedPeer = conversations.conversationsByID.count != countBefore
            // Keep the actively open conversation read even if the folded alias
            // contained a recent (< 60s) incoming message without a persisted receipt.
            conversations.markRead(.directPeer(selectedPeer))
        }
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
