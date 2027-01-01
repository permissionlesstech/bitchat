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
    func flushPersistedPrivateHistorySynchronously() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting else { return }
        completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()
        markPrivateHistoryPersisted()
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            acceptedDirectNostrNoisePeerIDs: acceptedDirectNostrNoisePeerIDs,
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
            acceptedDirectNostrNoisePeerIDs.removeAll()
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

    func completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded() {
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
        // The saved timers are known now. An outbox file from an earlier
        // session must hold nothing of a chat that is set to RAM-only.
        if snapshot.timersByPeerID.values.contains(.ephemeral) {
            messageRouter.refreshOutboxPersistence()
            groupOutboxStore?.refreshPersistence()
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
        if !snapshot.sentReadReceipts.isEmpty {
            sentReadReceipts.formUnion(snapshot.sentReadReceipts)
        }
        restoreWithheldReadReceipts(snapshot.withheldReadReceipts)
        restoreScopedReadReceipts(snapshot.scopedReadReceipts, withheld: snapshot.scopedWithheldReadReceipts)
        let snapshotAccepted = Set(snapshot.acceptedDirectNostrNoisePeerIDs.map { PeerID(str: $0) })
        let uniqueNoiseByShort: [String: PeerID] = snapshotAccepted.isEmpty ? [:] : EncryptedHistoryStore.uniqueNoisePeerByShortID(
            from: snapshot.nostrKeyMapping.keys.map { PeerID(str: $0) }
                + snapshot.messagesByPeerID.keys.map { PeerID(str: $0) }
        )
        var restoredUnreadPeers = Set<PeerID>()
        var restoredFirstUnreadByPeer: [PeerID: String] = [:]
        let unreadSet = Set(snapshot.unreadPeerIDs)
        for (rawPeerID, messages) in snapshot.messagesByPeerID where !messages.isEmpty {
            let peerID = PeerID(str: rawPeerID)
            let currentTimer = effectiveDisappearingTimer(for: peerID)
            guard currentTimer != .ephemeral else { continue }
            let canonicalPeerID = uniqueNoiseByShort[peerID.id] ?? peerID
            let mappedSenderPubkey = snapshot.nostrKeyMapping[rawPeerID]
                ?? nostrKeyMapping[peerID]
                ?? (canonicalPeerID != peerID ? (snapshot.nostrKeyMapping[canonicalPeerID.id] ?? nostrKeyMapping[canonicalPeerID]) : nil)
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
            if snapshotAccepted.contains(canonicalPeerID),
               effectiveDisappearingTimer(for: canonicalPeerID) != .ephemeral,
               let noiseKey = canonicalPeerID.noiseKey,
               let snapshotPubkey = snapshot.nostrKeyMapping[canonicalPeerID.id]
                   .flatMap(FavoritesPersistenceService.nostrPubkeyHex(from:)),
               let activePubkey = nostrKeyMapping[canonicalPeerID]
                   .flatMap(FavoritesPersistenceService.nostrPubkeyHex(from:)),
               activePubkey == snapshotPubkey,
               !identityManager.isBlocked(fingerprint: noiseKey.sha256Fingerprint()),
               !identityManager.isNostrBlocked(pubkeyHexLowercased: activePubkey),
               !(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey).map { $0.isMutual && $0.hasValidNostrPublicKey } ?? false),
               nostrPeerRouteStore.routes[noiseKey] == nil {
                if acceptedDirectNostrNoisePeerIDs.insert(canonicalPeerID).inserted {
                    needsDirectRouteSync = true
                }
            }
        }
        if needsDirectRouteSync {
            syncDirectNostrRoutes()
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

        // Messages that expired while the app was not running were dropped by
        // the load and never reach a timeline, so the expiry sweep cannot
        // delete their local media files. Do it here, after the kept messages
        // are in place, so a file that a kept message still names survives.
        cleanupLocalBLEMedia(in: encryptedHistoryStore.consumeMessagesDroppedAtLoad())
    }

    func persistPrivateHistoryImmediately() {
        historyPersistTask?.cancel()
        historyPersistTask = nil
        guard !isPanicResetting, !isRestoringPersistedHistory else { return }
        markPrivateHistoryPersisted()
        encryptedHistoryStore.save(
            from: conversations,
            nostrKeyMapping: nostrKeyMapping,
            acceptedDirectNostrNoisePeerIDs: acceptedDirectNostrNoisePeerIDs,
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
                acceptedDirectNostrNoisePeerIDs: self.acceptedDirectNostrNoisePeerIDs,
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
