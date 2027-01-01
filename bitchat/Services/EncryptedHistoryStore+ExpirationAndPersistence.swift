//
// EncryptedHistoryStore+ExpirationAndPersistence.swift
// bitchat
//
// Disappearing-message expiration filtering, snapshot construction/merging,
// and off-main ChaCha20-Poly1305 sealing/persistence for EncryptedHistoryStore.
//
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation

extension EncryptedHistoryStore {

    /// Maps each unambiguous 16-hex short peer ID to its sole canonical 64-hex
    /// Noise peer ID among `candidates`. Colliding short IDs are omitted.
    nonisolated static func uniqueNoisePeerByShortID(
        from candidates: some Sequence<PeerID>
    ) -> [String: PeerID] {
        let noisePeers = Set(candidates.filter { $0.prefix == .empty && $0.isNoiseKeyHex })
        return Dictionary(grouping: noisePeers, by: { $0.toShort().id })
            .compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    func buildSnapshot(
        from store: ConversationStore,
        nostrKeyMapping: [PeerID: String],
        acceptedDirectNostrNoisePeerIDs: Set<PeerID> = [],
        geoDMGeohashByPeerID: [PeerID: String],
        nostrWireModesByPubkey: [String: String],
        sentReadReceipts: Set<String>,
        withheldReadReceipts: Set<String>,
        scopedReadReceipts: Set<ScopedReadReceipt>,
        scopedWithheldReadReceipts: Set<ScopedReadReceipt>,
        pendingPushHandoffAckIDs: Set<String>,
        effectiveTimer: ((PeerID) -> DisappearingTimer)?,
        now: Date
    ) -> Snapshot {
        var messagesByPeerID: [String: [BitchatMessage]] = [:]
        var unreadPeerIDs: [String] = []
        var firstUnreadMessageIDByPeerID: [String: String] = [:]
        var mappedKeys: [String: String] = [:]
        var mappedGeohashes: [String: String] = [:]
        let trackPendingHandoffIDs = !pendingPushHandoffAckIDs.isEmpty
        let trackPlainReadIDs = !sentReadReceipts.isEmpty || !withheldReadReceipts.isEmpty
        let trackScopedReadIDs = !scopedReadReceipts.isEmpty || !scopedWithheldReadReceipts.isEmpty
        var persistedMessageIDs = Set<String>()
        var plainThreadIDs = Set<String>()
        var persistedIDsByThreadID: [String: Set<String>] = [:]

        for (id, conversation) in store.conversationsByID {
            guard case .direct(let handle) = id else { continue }
            let peerID = handle.routingPeerID
            let rawPeerID = peerID.id
            let chatTimer = effectiveTimer?(peerID) ?? timer(for: peerID)
            guard chatTimer != .ephemeral else { continue }

            let retained = Self.filterMessages(conversation.messages, timer: chatTimer, now: now)
            guard !retained.isEmpty else { continue }

            let isBoundedFull = retained.count == conversation.messages.count && retained.count <= Self.maxMessagesPerConversation
            let bounded = retained.count > Self.maxMessagesPerConversation
                ? Array(retained.suffix(Self.maxMessagesPerConversation))
                : retained
            let scopedThreadID = ScopedReadReceipt.threadID(for: peerID)
            let recordPlain = trackPlainReadIDs && scopedThreadID == nil
            let recordScoped = trackScopedReadIDs && scopedThreadID != nil
            if trackPendingHandoffIDs || recordPlain || recordScoped {
                var scopedThreadMessageIDs: Set<String>? = recordScoped ? Set<String>(minimumCapacity: bounded.count) : nil
                for message in bounded {
                    if trackPendingHandoffIDs {
                        persistedMessageIDs.insert(message.id)
                    }
                    if recordPlain {
                        plainThreadIDs.insert(message.id)
                    }
                    if recordScoped {
                        scopedThreadMessageIDs?.insert(message.id)
                    }
                }
                if let scopedThreadID, let scopedThreadMessageIDs {
                    persistedIDsByThreadID[scopedThreadID] = scopedThreadMessageIDs
                }
            }
            // `BitchatMessage` is a `Sendable` value type, so `bounded` is
            // already an isolated snapshot safe for off-main encoding.
            messagesByPeerID[rawPeerID] = bounded

            if conversation.isUnread {
                unreadPeerIDs.append(rawPeerID)
                if let firstUnreadID = conversation.firstUnreadMessageID {
                    let hasFirstUnread: Bool
                    if isBoundedFull {
                        hasFirstUnread = conversation.containsMessage(withID: firstUnreadID)
                    } else {
                        hasFirstUnread = bounded.contains { $0.id == firstUnreadID }
                    }
                    if hasFirstUnread {
                        firstUnreadMessageIDByPeerID[rawPeerID] = firstUnreadID
                    }
                }
            }
            if let nostrKey = nostrKeyMapping[peerID] {
                mappedKeys[rawPeerID] = nostrKey
            }
            if let geohash = geoDMGeohashByPeerID[peerID] {
                mappedGeohashes[rawPeerID] = geohash
            }
        }

        var timersByPeerID: [String: DisappearingTimer] = [:]
        for (peerID, timer) in timers where timer != .off {
            timersByPeerID[peerID.id] = timer
        }

        // Only seal read-receipt IDs for retained non-ephemeral messages so
        // RAM-only or disappeared chats never leak message IDs onto disk.
        // Plain records belong to mesh and Noise-key threads only.
        let retainedReadReceipts = sentReadReceipts.isEmpty ? [] : sentReadReceipts.intersection(plainThreadIDs).sorted()
        let retainedWithheldReceipts = withheldReadReceipts.isEmpty ? [] : withheldReadReceipts.intersection(plainThreadIDs).sorted()
        // Thread records are kept only while their own thread is saved
        // with the message.
        let retainedScopedReceipts = scopedReadReceipts.isEmpty ? [] : ScopedReadReceipt.sorted(ScopedReadReceipt.retained(
            Array(scopedReadReceipts), messageIDsByThreadID: persistedIDsByThreadID
        ))
        let retainedScopedWithheld = scopedWithheldReadReceipts.isEmpty ? [] : ScopedReadReceipt.sorted(ScopedReadReceipt.retained(
            Array(scopedWithheldReadReceipts), messageIDsByThreadID: persistedIDsByThreadID
        ))
        let retainedPendingPushHandoffAcks = pendingPushHandoffAckIDs.isEmpty ? [] : Array(
            pendingPushHandoffAckIDs.intersection(persistedMessageIDs).sorted()
                .suffix(Self.maxPendingPushHandoffAckIDs)
        )

        let cutoff = now.addingTimeInterval(-Self.deletedTombstoneTTL)
        let activeDeletedBefore = deletedBeforeByKey.filter { $0.value >= cutoff }
        if !acceptedDirectNostrNoisePeerIDs.isEmpty,
           messagesByPeerID.keys.contains(where: { $0.utf8.count == 16 }) {
            let uniqueNoiseByShort = Self.uniqueNoisePeerByShortID(
                from: Array(nostrKeyMapping.keys) + messagesByPeerID.keys.map { PeerID(str: $0) }
            )
            for rawPeerID in messagesByPeerID.keys where rawPeerID.utf8.count == 16 {
                guard let fullPeerID = uniqueNoiseByShort[PeerID(str: rawPeerID).id],
                      acceptedDirectNostrNoisePeerIDs.contains(fullPeerID),
                      mappedKeys[fullPeerID.id] == nil,
                      (effectiveTimer?(fullPeerID) ?? timer(for: fullPeerID)) != .ephemeral,
                      let nostrKey = nostrKeyMapping[fullPeerID] else { continue }
                mappedKeys[fullPeerID.id] = nostrKey
            }
        }
        let retainedAcceptedNoisePeerIDs = acceptedDirectNostrNoisePeerIDs
            .filter { $0.prefix == .empty && $0.isNoiseKeyHex && mappedKeys[$0.id] != nil }
            .map(\.id)
            .sorted()
        let retainedPubkeys = Set(mappedKeys.values.map { $0.lowercased() })
        let keptWireModes = nostrWireModesByPubkey.filter { retainedPubkeys.contains($0.key.lowercased()) }

        return Snapshot(
            messagesByPeerID: messagesByPeerID,
            timersByPeerID: timersByPeerID,
            unreadPeerIDs: unreadPeerIDs,
            firstUnreadMessageIDByPeerID: firstUnreadMessageIDByPeerID,
            nostrKeyMapping: mappedKeys,
            acceptedDirectNostrNoisePeerIDs: retainedAcceptedNoisePeerIDs,
            geoDMGeohashByPeerID: mappedGeohashes,
            nostrWireModesByPubkey: keptWireModes,
            sentReadReceipts: retainedReadReceipts,
            withheldReadReceipts: retainedWithheldReceipts,
            scopedReadReceipts: retainedScopedReceipts,
            scopedWithheldReadReceipts: retainedScopedWithheld,
            pendingPushHandoffAckIDs: retainedPendingPushHandoffAcks,
            deletedMessageIDs: deletedMessageIDs,
            deletedThreadMessages: deletedThreadMessages,
            deletedBeforeByKey: activeDeletedBefore
        )
    }


    // MARK: - Expiration Filtering

    nonisolated static func prunedSnapshot(_ snapshot: Snapshot, now: Date) -> Snapshot {
        let (pruned, orphanedMedia, _) = pruneSnapshotCollectingOrphanedMedia(snapshot, now: now)
        if !orphanedMedia.isEmpty {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    for descriptor in orphanedMedia {
                        BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                    }
                }
            } else {
                Task { @MainActor in
                    for descriptor in orphanedMedia {
                        BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                    }
                }
            }
        }
        return pruned
    }

    nonisolated static func pruneSnapshotCollectingOrphanedMedia(
        _ snapshot: Snapshot,
        now: Date
    ) -> (
        snapshot: Snapshot,
        orphanedDescriptors: [EncryptedRemoteMediaDescriptor],
        droppedMessages: [BitchatMessage]
    ) {
        var prunedMessages: [String: [BitchatMessage]] = [:]
        var validUnread: [String] = []
        var validFirstUnread: [String: String] = [:]
        let unreadSet = Set(snapshot.unreadPeerIDs)
        var droppedMessages: [BitchatMessage] = []

        for (rawPeerID, messages) in snapshot.messagesByPeerID {
            let timer = snapshot.timersByPeerID[rawPeerID] ?? .off
            guard timer != .ephemeral else {
                droppedMessages.append(contentsOf: messages)
                continue
            }
            let retained = filterMessages(messages, timer: timer, now: now)
            if retained.count < messages.count {
                let retainedIDs = Set(retained.map(\.id))
                droppedMessages.append(contentsOf: messages.filter { !retainedIDs.contains($0.id) })
            }
            guard !retained.isEmpty else { continue }
            let bounded: [BitchatMessage]
            if retained.count > maxMessagesPerConversation {
                let overflow = retained.count - maxMessagesPerConversation
                droppedMessages.append(contentsOf: retained.prefix(overflow))
                bounded = Array(retained.suffix(maxMessagesPerConversation))
            } else {
                bounded = retained
            }
            prunedMessages[rawPeerID] = bounded
            if unreadSet.contains(rawPeerID) {
                validUnread.append(rawPeerID)
                if let savedAnchorID = snapshot.firstUnreadMessageIDByPeerID[rawPeerID],
                   bounded.contains(where: { $0.id == savedAnchorID }) {
                    validFirstUnread[rawPeerID] = savedAnchorID
                }
            }
        }

        var orphanedDescriptors: [EncryptedRemoteMediaDescriptor] = []
        if !droppedMessages.isEmpty {
            var survivingCacheKeys = Set<String>()
            for messages in prunedMessages.values {
                for message in messages {
                    if let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content),
                       let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor) {
                        survivingCacheKeys.insert(cacheKey)
                    }
                }
            }
            var seenRemovedKeys = Set<String>()
            for message in droppedMessages {
                if let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content),
                   let cacheKey = BlossomMediaService.decryptedCacheKey(for: descriptor) {
                    if !survivingCacheKeys.contains(cacheKey),
                       seenRemovedKeys.insert(cacheKey).inserted {
                        orphanedDescriptors.append(descriptor)
                    }
                }
            }
        }

        let activeTimers = snapshot.timersByPeerID.filter { $0.value != .off }
        let snapshotAccepted = Set(snapshot.acceptedDirectNostrNoisePeerIDs.map { PeerID(str: $0) })
        var keptFullNoiseIDs = Set<String>()
        if !snapshotAccepted.isEmpty,
           prunedMessages.keys.contains(where: { $0.utf8.count == 16 }) {
            let uniqueNoiseByShort = uniqueNoisePeerByShortID(
                from: snapshot.nostrKeyMapping.keys.map { PeerID(str: $0) }
                    + prunedMessages.keys.map { PeerID(str: $0) }
            )
            for rawPeerID in prunedMessages.keys where rawPeerID.utf8.count == 16 {
                if let fullPeerID = uniqueNoiseByShort[PeerID(str: rawPeerID).id],
                   snapshotAccepted.contains(fullPeerID),
                   snapshot.timersByPeerID[fullPeerID.id] != .ephemeral {
                    keptFullNoiseIDs.insert(fullPeerID.id)
                }
            }
        }
        let keptKeys = snapshot.nostrKeyMapping.filter { rawPeerID, _ in
            prunedMessages[rawPeerID] != nil || keptFullNoiseIDs.contains(PeerID(str: rawPeerID).id)
        }
        let keptKeyPeerIDs = Set(keptKeys.keys.map { PeerID(str: $0).id })
        let keptAcceptedNoisePeerIDs = snapshotAccepted.compactMap { peerID -> String? in
            guard peerID.prefix == .empty,
                  peerID.isNoiseKeyHex,
                  snapshot.timersByPeerID[peerID.id] != .ephemeral,
                  snapshot.timersByPeerID[peerID.toShort().id] != .ephemeral,
                  keptKeyPeerIDs.contains(peerID.id) else { return nil }
            return peerID.id
        }.sorted()
        let keptGeohashes = snapshot.geoDMGeohashByPeerID.filter { prunedMessages[$0.key] != nil }
        let keptPubkeys = Set(keptKeys.values.map { $0.lowercased() })
        let keptWireModes = snapshot.nostrWireModesByPubkey.filter { keptPubkeys.contains($0.key.lowercased()) }
        // Plain records belong to mesh and Noise-key threads only.
        let retainedPlainIDs = ScopedReadReceipt.plainThreadMessageIDs(prunedMessages)
        let keptReadReceipts = snapshot.sentReadReceipts.filter { retainedPlainIDs.contains($0) }
        let keptWithheldReceipts = snapshot.withheldReadReceipts.filter { retainedPlainIDs.contains($0) }
        let retainedIDsByThreadID = prunedMessages.mapValues { Set($0.map(\.id)) }
        let keptScopedReceipts = ScopedReadReceipt.retained(
            snapshot.scopedReadReceipts, messageIDsByThreadID: retainedIDsByThreadID
        )
        let keptScopedWithheld = ScopedReadReceipt.retained(
            snapshot.scopedWithheldReadReceipts, messageIDsByThreadID: retainedIDsByThreadID
        )
        let retainedAllMessageIDs = Set(prunedMessages.values.flatMap { $0.map(\.id) })
        let keptPendingPushHandoffAcks = Array(
            snapshot.pendingPushHandoffAckIDs
                .filter { retainedAllMessageIDs.contains($0) }
                .suffix(maxPendingPushHandoffAckIDs)
        )
        let tombstoneCutoff = now.addingTimeInterval(-deletedTombstoneTTL)
        let keptDeletedBefore = snapshot.deletedBeforeByKey.filter { $0.value >= tombstoneCutoff }
        let keptDeletedIDs = snapshot.deletedMessageIDs.count > maxDeletedMessageIDs
            ? Array(snapshot.deletedMessageIDs.suffix(maxDeletedMessageIDs))
            : snapshot.deletedMessageIDs
        let keptDeletedThreadMessages = Array(snapshot.deletedThreadMessages.suffix(maxDeletedMessageIDs))

        let pruned = Snapshot(
            version: Snapshot.currentVersion,
            messagesByPeerID: prunedMessages,
            timersByPeerID: activeTimers,
            unreadPeerIDs: validUnread,
            firstUnreadMessageIDByPeerID: validFirstUnread,
            nostrKeyMapping: keptKeys,
            acceptedDirectNostrNoisePeerIDs: keptAcceptedNoisePeerIDs,
            geoDMGeohashByPeerID: keptGeohashes,
            nostrWireModesByPubkey: keptWireModes,
            sentReadReceipts: keptReadReceipts,
            withheldReadReceipts: keptWithheldReceipts,
            scopedReadReceipts: keptScopedReceipts,
            scopedWithheldReadReceipts: keptScopedWithheld,
            pendingPushHandoffAckIDs: keptPendingPushHandoffAcks,
            deletedMessageIDs: keptDeletedIDs,
            deletedThreadMessages: keptDeletedThreadMessages,
            deletedBeforeByKey: keptDeletedBefore
        )
        return (pruned, orphanedDescriptors, droppedMessages)
    }

    static func mergeSnapshots(
        disk: Snapshot?,
        live: Snapshot,
        timers: [PeerID: DisappearingTimer],
        now: Date
    ) -> Snapshot {
        guard let disk else { return prunedSnapshot(live, now: now) }
        var timersByPeerID: [String: DisappearingTimer] = [:]
        for (peerID, timer) in timers where timer != .off {
            timersByPeerID[peerID.id] = timer
        }
        for (rawID, timer) in disk.timersByPeerID where timer != .off {
            timersByPeerID[rawID] = DisappearingTimer.stricter(timersByPeerID[rawID] ?? .off, timer)
        }
        for (rawID, timer) in live.timersByPeerID where timer != .off {
            timersByPeerID[rawID] = DisappearingTimer.stricter(timersByPeerID[rawID] ?? .off, timer)
        }

        var mergedKeys = disk.nostrKeyMapping
        for (k, v) in live.nostrKeyMapping { mergedKeys[k] = v }
        var mergedAccepted = Set(live.acceptedDirectNostrNoisePeerIDs.map { PeerID(str: $0).id })
        for rawID in disk.acceptedDirectNostrNoisePeerIDs {
            let normalizedID = PeerID(str: rawID).id
            if let livePubkey = (live.nostrKeyMapping[rawID] ?? live.nostrKeyMapping[normalizedID])?.lowercased(),
               let diskPubkey = (disk.nostrKeyMapping[rawID] ?? disk.nostrKeyMapping[normalizedID])?.lowercased(),
               livePubkey != diskPubkey {
                continue
            }
            mergedAccepted.insert(normalizedID)
        }
        var mergedGeo = disk.geoDMGeohashByPeerID
        for (k, v) in live.geoDMGeohashByPeerID { mergedGeo[k] = v }
        var mergedModes = disk.nostrWireModesByPubkey
        for (k, v) in live.nostrWireModesByPubkey { mergedModes[k] = v }

        var seenDeletedIDs = Set<String>()
        let mergedDeletedIDs = (disk.deletedMessageIDs + live.deletedMessageIDs).filter {
            !$0.isEmpty && seenDeletedIDs.insert($0).inserted
        }
        var mergedDeletedBefore = disk.deletedBeforeByKey
        for (k, v) in live.deletedBeforeByKey {
            let normalized = k.lowercased()
            mergedDeletedBefore[normalized] = max(mergedDeletedBefore[normalized] ?? .distantPast, v)
        }

        var seenThreadTombstones = Set<ThreadTombstone>()
        let mergedDeletedThreadMessages = (disk.deletedThreadMessages + live.deletedThreadMessages)
            .filter { seenThreadTombstones.insert($0).inserted }

        let allPeerIDs = Set(disk.messagesByPeerID.keys).union(live.messagesByPeerID.keys)
        let uniqueNoiseByShort: [String: PeerID] = allPeerIDs.contains(where: { $0.utf8.count == 16 })
            ? uniqueNoisePeerByShortID(from: mergedKeys.keys.map { PeerID(str: $0) } + allPeerIDs.map { PeerID(str: $0) })
            : [:]
        var mergedMessages: [String: [BitchatMessage]] = [:]
        for rawID in allPeerIDs {
            let threadID = ScopedReadReceipt.threadID(for: PeerID(str: rawID))
            let peerCutoff = mergedDeletedBefore[rawID.lowercased()]
            let pubkeyCutoff = (mergedKeys[rawID] ?? uniqueNoiseByShort[rawID.lowercased()].flatMap { mergedKeys[$0.id] })
                .flatMap { mergedDeletedBefore[$0.lowercased()] }
            var byID: [String: BitchatMessage] = [:]
            var ordered: [BitchatMessage] = []
            for msg in (disk.messagesByPeerID[rawID] ?? []) + (live.messagesByPeerID[rawID] ?? []) {
                if let threadID {
                    if seenThreadTombstones.contains(ThreadTombstone(threadID: threadID, messageID: msg.id)) { continue }
                } else if seenDeletedIDs.contains(msg.id) {
                    continue
                }
                if let peerCutoff, msg.timestamp <= peerCutoff { continue }
                if let pubkeyCutoff, msg.timestamp <= pubkeyCutoff { continue }
                if let existing = byID[msg.id] {
                    if !Conversation.shouldSkipStatusUpdate(current: existing.deliveryStatus, new: msg.deliveryStatus) {
                        byID[msg.id] = existing.withDeliveryStatus(msg.deliveryStatus)
                    }
                } else {
                    byID[msg.id] = msg
                    ordered.append(msg)
                }
            }
            ordered.sort { $0.timestamp < $1.timestamp }
            let retained = ordered.compactMap { byID[$0.id] }
            if !retained.isEmpty {
                mergedMessages[rawID] = retained
            }
        }

        let mergedUnread = Array(Set(disk.unreadPeerIDs).union(live.unreadPeerIDs))
            .filter { mergedMessages[$0] != nil }
        var mergedFirstUnread: [String: String] = [:]
        for rawID in mergedUnread {
            let ordered = mergedMessages[rawID] ?? []
            let diskAnchor = disk.firstUnreadMessageIDByPeerID[rawID]
            let liveAnchor = live.firstUnreadMessageIDByPeerID[rawID]
            let diskIdx = diskAnchor.flatMap { id in ordered.firstIndex(where: { $0.id == id }) }
            let liveIdx = liveAnchor.flatMap { id in ordered.firstIndex(where: { $0.id == id }) }
            switch (diskIdx, liveIdx) {
            case let (d?, l?):
                mergedFirstUnread[rawID] = d <= l ? diskAnchor : liveAnchor
            case (_?, nil):
                mergedFirstUnread[rawID] = diskAnchor
            case (nil, _?):
                mergedFirstUnread[rawID] = liveAnchor
            case (nil, nil):
                break
            }
        }
        let mergedReceipts = Array(Set(disk.sentReadReceipts).union(live.sentReadReceipts)).sorted()
        let mergedWithheld = Array(Set(disk.withheldReadReceipts).union(live.withheldReadReceipts)).sorted()
        let mergedScoped = ScopedReadReceipt.sorted(Set(disk.scopedReadReceipts).union(live.scopedReadReceipts))
        let mergedScopedWithheld = ScopedReadReceipt.sorted(
            Set(disk.scopedWithheldReadReceipts).union(live.scopedWithheldReadReceipts)
        )
        let mergedPendingPushHandoffAcks = Array(
            Set(disk.pendingPushHandoffAckIDs).union(live.pendingPushHandoffAckIDs)
        ).sorted()

        return prunedSnapshot(
            Snapshot(
                messagesByPeerID: mergedMessages,
                timersByPeerID: timersByPeerID,
                unreadPeerIDs: mergedUnread,
                firstUnreadMessageIDByPeerID: mergedFirstUnread,
                nostrKeyMapping: mergedKeys,
                acceptedDirectNostrNoisePeerIDs: Array(mergedAccepted),
                geoDMGeohashByPeerID: mergedGeo,
                nostrWireModesByPubkey: mergedModes,
                sentReadReceipts: mergedReceipts,
                withheldReadReceipts: mergedWithheld,
                scopedReadReceipts: mergedScoped,
                scopedWithheldReadReceipts: mergedScopedWithheld,
                pendingPushHandoffAckIDs: mergedPendingPushHandoffAcks,
                deletedMessageIDs: mergedDeletedIDs,
                deletedThreadMessages: mergedDeletedThreadMessages,
                deletedBeforeByKey: mergedDeletedBefore
            ),
            now: now
        )
    }

    nonisolated static func filterMessages(
        _ messages: [BitchatMessage],
        timer: DisappearingTimer,
        now: Date
    ) -> [BitchatMessage] {
        switch timer {
        case .off:
            return messages
        case .ephemeral:
            return []
        case .hours24, .days7:
            guard let duration = timer.duration else { return messages }
            let cutoff = now.addingTimeInterval(-duration)
            return messages.filter { $0.timestamp >= cutoff }
        }
    }

    // MARK: - Internals


    func clearDiskFileOnly() {
        fileStore.removeIgnoringErrors()
    }

    func persistSnapshot(_ snapshot: Snapshot, synchronous: Bool) {
        guard fileStore.fileURL != nil else { return }
        // Advance writeGate so any older still-queued off-main encode/seal
        // becomes a no-op (latest-wins coalescing) without cancelling loads.
        let expectedLifecycle = generationGate.current()
        let expectedWrite = writeGate.bump()
        let lifecycleGate = generationGate
        let coalescingGate = writeGate
        let shouldExecute: @Sendable () -> Bool = {
            lifecycleGate.matches(expectedLifecycle) && coalescingGate.matches(expectedWrite)
        }
        if snapshot.isEmpty {
            fileStore.removeOffMain(shouldExecute: shouldExecute)
            if synchronous {
                fileStore.drainPendingWrites()
            }
            return
        }
        guard let key = resolveOrCreateKey() else {
            if loadUnavailable {
                deferredSaveWhileUnavailable = true
                if onProtectedDataRecovery == nil {
                    pendingUnavailableSnapshot = snapshot
                }
            }
            return
        }
        let store = fileStore
        let sealed = sealedStore
        // Move multi-MB JSONEncoder().encode + ChaChaPoly.seal completely off @MainActor.
        fileStore.performOffMain { [weak self] in
            guard shouldExecute() else { return }
            do {
                let payload = try sealed.sealJSON(snapshot, using: key)
                guard shouldExecute() else { return }
                try store.writeRaw(payload)
            } catch {
                SecureLogger.error("Failed to seal and persist private history: \(error)", category: .security)
                if !AppSupportFileStore.isMissingFileError(error) {
                    Task { @MainActor [weak self] in
                        guard let self, lifecycleGate.matches(expectedLifecycle) else { return }
                        self.loadUnavailable = true
                        self.deferredSaveWhileUnavailable = true
                        if self.onProtectedDataRecovery == nil {
                            self.pendingUnavailableSnapshot = snapshot
                        }
                    }
                }
            }
        }
        if synchronous {
            fileStore.drainPendingWrites()
        }
    }

    func resolveExistingKey() -> SealedKeyLookupResult {
        if let cachedKey {
            return .available(cachedKey)
        }
        let result = SealedFileStore.lookupExistingKey(in: keychain, key: Self.encryptionKeyName)
        switch result {
        case .available(let key):
            cachedKey = key
        case .missing:
            break
        case .unavailable:
            SecureLogger.warning("Private history key unavailable; deferring load/save", category: .security)
        }
        return result
    }

    func resolveOrCreateKey() -> SymmetricKey? {
        SealedFileStore.loadOrCreateKey(
            in: keychain,
            key: Self.encryptionKeyName,
            cached: &cachedKey,
            onUnavailable: {
                loadUnavailable = true
                SecureLogger.warning("Private history key unavailable; skipping write", category: .security)
            }
        )
    }
}
