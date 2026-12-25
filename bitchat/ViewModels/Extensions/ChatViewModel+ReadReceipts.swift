//
// ChatViewModel+ReadReceipts.swift
// bitchat
//

import BitFoundation
import Foundation

extension ChatViewModel {
    /// Scrubs any legacy plaintext `UserDefaults["sentReadReceipts"]` key and
    /// flushes the sealed history store synchronously (used on backgrounding,
    /// termination, and panic wipe).
    func flushPersistedReadReceiptsSynchronously() {
        if readReceiptsDefaults.object(forKey: "sentReadReceipts") != nil {
            readReceiptsDefaults.removeObject(forKey: "sentReadReceipts")
        }
        flushPersistedPrivateHistorySynchronously()
    }


    func clearGeoDeliveryAcksForPanic() {
        sentGeoDeliveryAcks.removeAll(keepingCapacity: false)
        pendingDeliveryReceipts.removeAll(keepingCapacity: false)
        let hadPending = !persistedPendingDeliveryAckIDs.isEmpty
        pendingPushHandoffAckIDs.removeAll(keepingCapacity: false)
        unconfirmedDeliveryAcks.removeAll(keepingCapacity: false)
        if hadPending {
            notifyReadStateMutated()
        }
    }

    @MainActor
    private func notifyReadStateMutated() {
        guard !isRestoringPersistedHistory else { return }
        schedulePersistPrivateHistory()
    }

    /// Whether a read receipt has already been recorded for `messageID`.
    @MainActor
    func hasSentReadReceipt(_ messageID: String) -> Bool {
        sentReadReceipts.contains(messageID)
    }

    /// Records that a read receipt is being sent for `messageID`.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @MainActor
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool {
        let inserted = sentReadReceipts.insert(messageID).inserted
        if inserted {
            notifyReadStateMutated()
        }
        return inserted
    }

    /// Whether the read of `messageID` was recorded with its READ withheld.
    @MainActor
    func hasWithheldReadReceipt(_ messageID: String) -> Bool {
        withheldReadReceipts.contains(messageID)
    }

    /// Records the read of `messageID` as handled without a READ, because
    /// receipts are off. Returns `false` when the read was already recorded
    /// (sent or withheld); a sent READ then stays a sent READ.
    @MainActor
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool {
        guard sentReadReceipts.insert(messageID).inserted else { return false }
        withheldReadReceipts.insert(messageID)
        notifyReadStateMutated()
        return true
    }

    /// Restores withheld IDs from the sealed history snapshot.
    @MainActor
    func restoreWithheldReadReceipts(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let beforeSent = sentReadReceipts.count
        let beforeWithheld = withheldReadReceipts.count
        sentReadReceipts.formUnion(ids)
        withheldReadReceipts.formUnion(ids)
        if sentReadReceipts.count != beforeSent || withheldReadReceipts.count != beforeWithheld {
            notifyReadStateMutated()
        }
    }

    /// Restores the scoped read records from the sealed history snapshot.
    @MainActor
    func restoreScopedReadReceipts(_ records: [ScopedReadReceipt], withheld: [ScopedReadReceipt]) {
        guard !records.isEmpty || !withheld.isEmpty else { return }
        let beforeScoped = scopedReadReceipts.count
        let beforeWithheld = scopedWithheldReadReceipts.count
        scopedReadReceipts.formUnion(records)
        scopedReadReceipts.formUnion(withheld)
        scopedWithheldReadReceipts.formUnion(withheld)
        if scopedReadReceipts.count != beforeScoped || scopedWithheldReadReceipts.count != beforeWithheld {
            notifyReadStateMutated()
        }
    }

    /// Clears all read tracking (panic wipe).
    @MainActor
    func clearReadReceiptsForPanic() {
        let hadAny = !sentReadReceipts.isEmpty
            || !withheldReadReceipts.isEmpty
            || !scopedReadReceipts.isEmpty
            || !scopedWithheldReadReceipts.isEmpty
        sentReadReceipts.removeAll()
        withheldReadReceipts.removeAll()
        scopedReadReceipts.removeAll()
        scopedWithheldReadReceipts.removeAll()
        pendingConfirmedPlainReadReceipts.removeAll()
        pendingConfirmedScopedReadReceipts.removeAll()
        migratedPendingReadTargets.removeAll()
        if hadAny {
            notifyReadStateMutated()
        }
    }

    // MARK: Read records per thread

    /// Whether the read of `messageID` in `peerID`'s thread is handled: its
    /// READ was sent, or withheld because receipts were off. A `nostr_`
    /// thread keeps its own records; other threads share the plain set.
    @MainActor
    func hasHandledRead(_ messageID: String, in peerID: PeerID) -> Bool {
        isReadHandled(messageID, threadID: ScopedReadReceipt.threadID(for: peerID))
    }

    /// Records that a READ for `messageID` in `peerID`'s thread is being sent.
    /// Returns `false` when that thread already recorded the read.
    @MainActor
    @discardableResult
    func markReadReceiptSent(_ messageID: String, in peerID: PeerID) -> Bool {
        recordHandledRead(messageID, threadID: ScopedReadReceipt.threadID(for: peerID), withheld: false)
    }

    /// Records the read of `messageID` in `peerID`'s thread as handled without
    /// a READ (receipts off). Returns `false` when the read was already recorded.
    @MainActor
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String, in peerID: PeerID) -> Bool {
        recordHandledRead(messageID, threadID: ScopedReadReceipt.threadID(for: peerID), withheld: true)
    }

    /// Keeps handled reads handled when a `nostr_` account alias folds into
    /// its Noise-key thread, so no READ goes out twice for one message.
    @MainActor
    func carryReadRecords(from source: PeerID, to destination: PeerID) {
        let sourceThreadID = ScopedReadReceipt.threadID(for: source)
        let destinationThreadID = ScopedReadReceipt.threadID(for: destination)
        guard sourceThreadID != destinationThreadID else { return }
        var seen = Set<String>()
        var didMutate = false
        for message in privateMessages(for: source) {
            guard seen.insert(message.id).inserted,
                  isReadHandled(message.id, threadID: sourceThreadID) else { continue }
            if recordHandledReadWithoutNotify(
                message.id,
                threadID: destinationThreadID,
                withheld: isReadWithheld(message.id, threadID: sourceThreadID)
            ) {
                carryPendingReadState(
                    messageID: message.id,
                    sourceThreadID: sourceThreadID,
                    destination: destination,
                    destinationThreadID: destinationThreadID
                )
                didMutate = true
            }
        }
        for message in privateMessages(for: destination) {
            guard seen.insert(message.id).inserted,
                  isReadHandled(message.id, threadID: sourceThreadID) else { continue }
            if recordHandledReadWithoutNotify(
                message.id,
                threadID: destinationThreadID,
                withheld: isReadWithheld(message.id, threadID: sourceThreadID)
            ) {
                carryPendingReadState(
                    messageID: message.id,
                    sourceThreadID: sourceThreadID,
                    destination: destination,
                    destinationThreadID: destinationThreadID
                )
                didMutate = true
            }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    @MainActor
    private func carryPendingReadState(
        messageID: String,
        sourceThreadID: String?,
        destination: PeerID,
        destinationThreadID: String?
    ) {
        if let sourceThreadID {
            let sourceRecord = ScopedReadReceipt(threadID: sourceThreadID, messageID: messageID)
            guard pendingConfirmedScopedReadReceipts.contains(sourceRecord) else { return }
            if let destinationThreadID {
                pendingConfirmedScopedReadReceipts.insert(
                    ScopedReadReceipt(threadID: destinationThreadID, messageID: messageID)
                )
            } else {
                pendingConfirmedPlainReadReceipts.insert(messageID)
            }
            migratedPendingReadTargets[sourceRecord] = destination
        } else if let destinationThreadID, pendingConfirmedPlainReadReceipts.contains(messageID) {
            pendingConfirmedScopedReadReceipts.insert(
                ScopedReadReceipt(threadID: destinationThreadID, messageID: messageID)
            )
        }
    }

    @MainActor
    private func isReadHandled(_ messageID: String, threadID: String?) -> Bool {
        guard let threadID else { return sentReadReceipts.contains(messageID) }
        return scopedReadReceipts.contains(ScopedReadReceipt(threadID: threadID, messageID: messageID))
    }

    @MainActor
    private func isReadWithheld(_ messageID: String, threadID: String?) -> Bool {
        guard let threadID else { return withheldReadReceipts.contains(messageID) }
        return scopedWithheldReadReceipts.contains(ScopedReadReceipt(threadID: threadID, messageID: messageID))
    }

    @MainActor
    @discardableResult
    private func recordHandledReadWithoutNotify(_ messageID: String, threadID: String?, withheld: Bool) -> Bool {
        guard let threadID else {
            guard sentReadReceipts.insert(messageID).inserted else { return false }
            if withheld {
                withheldReadReceipts.insert(messageID)
            }
            return true
        }
        let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
        guard scopedReadReceipts.insert(record).inserted else { return false }
        if withheld {
            scopedWithheldReadReceipts.insert(record)
        }
        return true
    }

    @MainActor
    @discardableResult
    private func recordHandledRead(_ messageID: String, threadID: String?, withheld: Bool) -> Bool {
        let inserted = recordHandledReadWithoutNotify(messageID, threadID: threadID, withheld: withheld)
        if inserted {
            notifyReadStateMutated()
        }
        return inserted
    }

    /// Drops the `nostr_` thread records whose thread no longer holds the
    /// message. Returns the number of records removed.
    @MainActor
    func pruneStaleThreadReadRecords() -> Int {
        guard !scopedReadReceipts.isEmpty else { return 0 }
        let before = scopedReadReceipts.count
        let kept = scopedReadReceipts.filter { record in
            conversations.conversationsByID[.directPeer(PeerID(str: record.threadID))]?
                .containsMessage(withID: record.messageID) == true
        }
        let removed = before - kept.count
        if removed > 0 {
            scopedReadReceipts = kept
            scopedWithheldReadReceipts.formIntersection(kept)
            notifyReadStateMutated()
        }
        return removed
    }

    /// Records that the identity `identityPubkeyHex` is sending a Nostr
    /// DELIVERED ack for `messageID`. Returns `false` when that identity
    /// already recorded one — the caller must skip sending.
    @MainActor
    @discardableResult
    func markGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool {
        sentGeoDeliveryAcks.insert(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        ).inserted
    }

    /// Whether the identity `identityPubkeyHex` sent a DELIVERED ack for `messageID`.
    @MainActor
    func hasSentGeoDeliveryAck(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool {
        sentGeoDeliveryAcks.contains(NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex))
    }

    /// Removes a recorded Nostr DELIVERED ack marker after a failed NIP-01 `OK`
    /// so the ACK can be retried cleanly on reconnect/backoff.
    @MainActor
    func unmarkGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) {
        sentGeoDeliveryAcks.remove(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        )
    }

    /// Records that an account DM owes a DELIVERED ack until a relay accepts it.
    @MainActor
    func recordUnconfirmedDeliveryAck(_ messageID: String, fromIdentity identityPubkeyHex: String) {
        let key = NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        if unconfirmedDeliveryAcks.insert(key).inserted {
            notifyReadStateMutated()
        }
    }

    /// Buffers an authenticated DELIVERED/READ receipt that arrived before
    /// initial encrypted history restore completed. Upgrades `.delivered` to
    /// `.read` if both arrive while restore is pending.
    @MainActor
    func bufferPendingDeliveryReceipt(
        messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>
    ) {
        bufferPendingDeliveryReceipt(
            messageID: messageID,
            status: status,
            from: peerIDAliases,
            senderPubkey: nil,
            isAccountScoped: true
        )
    }

    @MainActor
    func bufferPendingDeliveryReceipt(
        messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>,
        senderPubkey: String?,
        isAccountScoped: Bool
    ) {
        guard !peerIDAliases.isEmpty else { return }
        let normalizedPubkey = isAccountScoped ? senderPubkey?.lowercased() : nil
        // Only coalesce buffered entries for the same message ID when they share
        // the same scope (account vs location GeoDM) AND an authenticated peer
        // alias or account Nostr pubkey; disjoint peers or distinct location vs
        // account threads stay isolated.
        if let index = pendingDeliveryReceipts.firstIndex(where: { existing in
            guard existing.messageID == messageID,
                  existing.isAccountScoped == isAccountScoped else { return false }
            if !existing.peerIDAliases.isDisjoint(with: peerIDAliases) {
                return true
            }
            if isAccountScoped,
               let normalizedPubkey,
               let existingPubkey = existing.senderPubkey?.lowercased(),
               normalizedPubkey == existingPubkey {
                return true
            }
            return false
        }) {
            pendingDeliveryReceipts[index].peerIDAliases.formUnion(peerIDAliases)
            if let normalizedPubkey, pendingDeliveryReceipts[index].senderPubkey == nil {
                pendingDeliveryReceipts[index].senderPubkey = normalizedPubkey
            }
            if case .read = status {
                pendingDeliveryReceipts[index].status = status
            }
            return
        }
        if pendingDeliveryReceipts.count >= Self.pendingDeliveryReceiptCap {
            pendingDeliveryReceipts.removeFirst()
        }
        pendingDeliveryReceipts.append(
            PendingDeliveryReceipt(
                messageID: messageID,
                status: status,
                peerIDAliases: peerIDAliases,
                senderPubkey: normalizedPubkey,
                isAccountScoped: isAccountScoped
            )
        )
    }

    @MainActor
    func clearPendingDeliveryReceipts() {
        pendingDeliveryReceipts.removeAll(keepingCapacity: false)
    }

    /// Replays any authenticated DELIVERED/READ receipts buffered before
    /// encrypted history finished loading. Returns `true` if at least one
    /// restored outgoing message upgraded its delivery status.
    @MainActor
    @discardableResult
    func replayPendingDeliveryReceiptsAfterHistoryRestore() -> Bool {
        guard !pendingDeliveryReceipts.isEmpty else { return false }
        let buffered = pendingDeliveryReceipts
        pendingDeliveryReceipts.removeAll(keepingCapacity: true)
        var appliedAny = false
        for receipt in buffered {
            guard receipt.isAccountScoped else {
                // Location-scoped GeoDM receipt: preserve the exact geohash-qualified
                // thread scope and never expand into account aliases or clear account outboxes.
                let scopedAliases = receipt.peerIDAliases
                if isOutgoingPrivateMessage(receipt.messageID, toAny: scopedAliases),
                   conversations.setDeliveryStatus(
                       receipt.status,
                       forMessageID: receipt.messageID,
                       inDirectPeerAliases: scopedAliases
                   ) {
                    confirmPrivateMediaDelivery(receipt.messageID)
                    appliedAny = true
                }
                continue
            }
            var expanded = receipt.peerIDAliases
            for alias in receipt.peerIDAliases {
                if let noiseKey = alias.noiseKey ?? noisePublicKey(for: alias),
                   noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                    let stable = PeerID(hexData: noiseKey)
                    expanded.insert(stable)
                    expanded.insert(stable.toShort())
                } else if alias.isShort, let stable = offlineStablePeerID(for: alias) {
                    expanded.insert(stable)
                }
            }
            if let pubkey = receipt.senderPubkey?.lowercased() {
                expanded.insert(PeerID(nostr_: pubkey))
                if let noiseKey = favoriteNoiseKey(forNostrPubkey: pubkey) {
                    let stable = PeerID(hexData: noiseKey)
                    expanded.insert(stable)
                    expanded.insert(stable.toShort())
                }
                for mapped in mappedPeerIDs(forNostrPubkeyHexLowercased: pubkey)
                where geoDMGeohashByPeerID[mapped] == nil {
                    expanded.insert(mapped)
                }
            }
            if deliveryCoordinator.updateAcknowledgedMessageDeliveryStatus(
                receipt.messageID,
                status: receipt.status,
                from: expanded
            ) {
                appliedAny = true
            }
        }
        return appliedAny
    }

    /// Records that `messageID` was pre-inserted via NSE push handoff and still
    /// needs its initial Nostr `DELIVERED` ACK once relay replay arrives.
    @MainActor
    func recordPendingPushHandoffAck(_ messageID: String) {
        if pendingPushHandoffAckIDs.count >= EncryptedHistoryStore.maxPendingPushHandoffAckIDs,
           !pendingPushHandoffAckIDs.contains(messageID) {
            pendingPushHandoffAckIDs.removeAll(keepingCapacity: true)
        }
        if pendingPushHandoffAckIDs.insert(messageID).inserted {
            notifyReadStateMutated()
        }
    }

    @MainActor
    func hasPendingPushHandoffAck(_ messageID: String) -> Bool {
        pendingPushHandoffAckIDs.contains(messageID)
    }

    /// Consumes a pending push-handoff ACK flag for `messageID`, returning `true`
    /// when a live `DELIVERED` ACK is still owed.
    @MainActor
    @discardableResult
    func consumePendingPushHandoffAck(_ messageID: String) -> Bool {
        guard pendingPushHandoffAckIDs.remove(messageID) != nil else { return false }
        notifyReadStateMutated()
        return true
    }

    /// Restores pending push-handoff ACK IDs from the sealed history snapshot,
    /// skipping any message not present in `validMessageIDs` or already ACKed
    /// during this session before async load settled.
    @MainActor
    func restorePendingPushHandoffAcks(_ ids: [String], validMessageIDs: Set<String>) {
        guard !ids.isEmpty else { return }
        let alreadyAckedIDs = Set(sentGeoDeliveryAcks.map(\.messageID))
        var didMutate = false
        for id in ids where validMessageIDs.contains(id) && !alreadyAckedIDs.contains(id) {
            if pendingPushHandoffAckIDs.insert(id).inserted {
                didMutate = true
            }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    /// Restores pending push-handoff ACK IDs from the sealed history snapshot,
    /// validating each ID via O(1) store index lookup instead of materializing
    /// all direct message IDs across every conversation.
    @MainActor
    func restorePendingPushHandoffAcks(_ ids: [String], isMessagePresent: (String) -> Bool) {
        guard !ids.isEmpty else { return }
        let alreadyAckedIDs = sentGeoDeliveryAcks.isEmpty ? Set<String>() : Set(sentGeoDeliveryAcks.map(\.messageID))
        var didMutate = false
        for id in ids where isMessagePresent(id) && !alreadyAckedIDs.contains(id) {
            if pendingPushHandoffAckIDs.insert(id).inserted {
                didMutate = true
            }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }

    /// Puts the restored DELIVERED acks back into the send queue. A relay
    /// replay cannot do this: the gift wrap of a handled message is already
    /// recorded as processed, and the sender does not wrap it again. An ack
    /// without a known sender address waits for the next new Nostr route.
    @MainActor
    func requeueRestoredDeliveryAcks(now: Date) {
        guard !pendingPushHandoffAckIDs.isEmpty, let identity = currentNostrIdentity() else { return }
        for messageID in pendingPushHandoffAckIDs {
            // A location chat can hold the same message ID as the account chat.
            for case .direct(let handle) in conversations.conversationIDs(forMessageID: messageID) {
                let peerID = handle.routingPeerID
                guard geoDMGeohashByPeerID[peerID] == nil,
                      let message = conversations.conversation(for: .directPeer(peerID)).message(withID: messageID) else {
                    continue
                }
                // `flushPendingDeliveryAcks` also gives an ack up after 24 hours.
                guard now.timeIntervalSince(message.timestamp) <= 24 * 60 * 60 else {
                    consumePendingPushHandoffAck(messageID)
                    continue
                }
                guard let senderPubkey = nostrKeyMapping[peerID]
                        ?? messageRouter.nostrTransport?.resolveRecipientNpub(for: peerID)
                        .flatMap(FavoritesPersistenceService.nostrPubkeyHex(from:)),
                      NostrPeerInteropStore.shared.mode(forPubkeyHex: senderPubkey)?.expectsPlaintextRumor != true else {
                    continue
                }
                privateConversationCoordinator.queueDeferredDeliveryAck(
                    messageID: messageID,
                    senderPubKey: senderPubkey,
                    from: identity,
                    in: peerID,
                    messageTimestamp: message.timestamp,
                    isGeohashDM: false,
                    consumesPushHandoffAck: true
                )
            }
        }
        privateConversationCoordinator.flushPendingDeliveryAcks(now: now)
    }

    /// Forgets that read receipts were sent for `ids` so READ acks can be
    /// re-sent after the peer reconnects. Withheld IDs stay recorded: no
    /// READ was sent for them, so there is nothing to re-send. Both callers
    /// are mesh events, so `nostr_` thread records are never touched here.
    @MainActor
    func unmarkReadReceiptsSent(_ ids: [String]) {
        guard !ids.isEmpty, !sentReadReceipts.isEmpty else { return }
        var didRemove = false
        for id in ids where !withheldReadReceipts.contains(id) {
            if sentReadReceipts.remove(id) != nil {
                didRemove = true
            }
            pendingConfirmedPlainReadReceipts.remove(id)
        }
        if didRemove {
            notifyReadStateMutated()
        }
    }

    /// Forgets a single unconfirmed Nostr READ receipt in `peerID`'s thread
    /// scope (plain or `nostr_`-scoped) so it retries on reconnect/chat-open.
    /// Withheld reads are never unmarked.
    @MainActor
    func unmarkReadReceiptSent(_ messageID: String, in peerID: PeerID?) {
        var didRemove = false
        if let peerID, let threadID = ScopedReadReceipt.threadID(for: peerID) {
            let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
            pendingConfirmedScopedReadReceipts.remove(record)
            if !scopedWithheldReadReceipts.contains(record),
               scopedReadReceipts.remove(record) != nil {
                didRemove = true
            }
        } else {
            pendingConfirmedPlainReadReceipts.remove(messageID)
            if !withheldReadReceipts.contains(messageID),
               sentReadReceipts.remove(messageID) != nil {
                didRemove = true
            }
            if let peerID, let nostrAlias = peerIdentityCoordinator.accountNostrPeerID(for: peerID),
               let threadID = ScopedReadReceipt.threadID(for: nostrAlias) {
                let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                pendingConfirmedScopedReadReceipts.remove(record)
                if !scopedWithheldReadReceipts.contains(record),
                   scopedReadReceipts.remove(record) != nil {
                    didRemove = true
                }
            }
        }
        if didRemove {
            notifyReadStateMutated()
        }
    }

    /// Wires confirmed Nostr ACK tracking onto `transport` so failed READ
    /// receipts unmark for retry, unconfirmed READs are never persisted as
    /// sent across crashes, and failed DELIVERED ACKs re-queue cleanly.
    @MainActor
    func configureNostrAckCallbacks(on transport: NostrTransport) {
        transport.onReadReceiptEnqueued = { [weak self] messageID, peerID in
            guard let self else { return }
            if let peerID, let threadID = ScopedReadReceipt.threadID(for: peerID) {
                self.pendingConfirmedScopedReadReceipts.insert(
                    ScopedReadReceipt(threadID: threadID, messageID: messageID)
                )
            } else {
                self.pendingConfirmedPlainReadReceipts.insert(messageID)
                if let peerID,
                   let nostrAlias = self.peerIdentityCoordinator.accountNostrPeerID(for: peerID),
                   let threadID = ScopedReadReceipt.threadID(for: nostrAlias) {
                    self.pendingConfirmedScopedReadReceipts.insert(
                        ScopedReadReceipt(threadID: threadID, messageID: messageID)
                    )
                }
            }
        }
        transport.onReadReceiptCompleted = { [weak self] messageID, peerID, accepted, suppressedByPolicy in
            guard let self else { return }
            var migratedDestination: PeerID?
            var clearedPending = false
            var markedWithheld = false
            if let peerID, let threadID = ScopedReadReceipt.threadID(for: peerID) {
                let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                clearedPending = self.pendingConfirmedScopedReadReceipts.remove(record) != nil
                if suppressedByPolicy, self.scopedReadReceipts.contains(record) {
                    markedWithheld = self.scopedWithheldReadReceipts.insert(record).inserted
                }
                if let migrated = self.migratedPendingReadTargets.removeValue(forKey: record) {
                    migratedDestination = migrated
                    if let migratedThreadID = ScopedReadReceipt.threadID(for: migrated) {
                        let migratedRecord = ScopedReadReceipt(threadID: migratedThreadID, messageID: messageID)
                        if self.pendingConfirmedScopedReadReceipts.remove(migratedRecord) != nil {
                            clearedPending = true
                        }
                        if suppressedByPolicy, self.scopedReadReceipts.contains(migratedRecord) {
                            markedWithheld = self.scopedWithheldReadReceipts.insert(migratedRecord).inserted || markedWithheld
                        }
                    } else {
                        if self.pendingConfirmedPlainReadReceipts.remove(messageID) != nil {
                            clearedPending = true
                        }
                        if suppressedByPolicy, self.sentReadReceipts.contains(messageID) {
                            markedWithheld = self.withheldReadReceipts.insert(messageID).inserted || markedWithheld
                        }
                    }
                }
            } else {
                if self.pendingConfirmedPlainReadReceipts.remove(messageID) != nil {
                    clearedPending = true
                }
                if suppressedByPolicy, self.sentReadReceipts.contains(messageID) {
                    markedWithheld = self.withheldReadReceipts.insert(messageID).inserted || markedWithheld
                }
                if let peerID,
                   let nostrAlias = self.peerIdentityCoordinator.accountNostrPeerID(for: peerID),
                   let threadID = ScopedReadReceipt.threadID(for: nostrAlias) {
                    let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                    if self.pendingConfirmedScopedReadReceipts.remove(record) != nil {
                        clearedPending = true
                    }
                    if suppressedByPolicy, self.scopedReadReceipts.contains(record) {
                        markedWithheld = self.scopedWithheldReadReceipts.insert(record).inserted || markedWithheld
                    }
                }
            }
            if accepted || suppressedByPolicy {
                if clearedPending || markedWithheld {
                    self.notifyReadStateMutated()
                }
            } else {
                self.unmarkReadReceiptSent(messageID, in: peerID)
                if let migratedDestination {
                    self.unmarkReadReceiptSent(messageID, in: migratedDestination)
                }
            }
        }
        transport.onDeliveryAckAccepted = { [weak self] messageID, identity in
            let key = NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identity.publicKeyHex)
            guard let self, self.unconfirmedDeliveryAcks.remove(key) != nil else { return }
            self.notifyReadStateMutated()
        }
        transport.onDeliveryAckSendFailed = { [weak self] failure in
            guard let self else { return }
            switch failure {
            case .geohash(let messageID, let recipientHex, let identity):
                self.privateConversationCoordinator.handleDeliveryAckSendFailed(
                    messageID: messageID,
                    senderPubKey: recipientHex,
                    from: identity
                )
            case .direct(let messageID, let peerID):
                guard self.conversations.directPeerID(forMessageID: messageID) != nil else { return }
                self.recordPendingPushHandoffAck(messageID)
                if let npub = self.messageRouter.nostrTransport?.resolveRecipientNpub(for: peerID),
                   let recipientHex = FavoritesPersistenceService.nostrPubkeyHex(from: npub),
                   let identity = self.currentNostrIdentity() {
                    self.privateConversationCoordinator.handleDeliveryAckSendFailed(
                        messageID: messageID,
                        senderPubKey: recipientHex,
                        from: identity,
                        in: peerID,
                        consumesPushHandoffAck: true
                    )
                }
            }
        }
    }

    /// Drops every recorded read receipt whose message ID is no longer valid,
    /// and every `nostr_` thread record whose thread no longer holds its
    /// message. Returns the number of records removed.
    @MainActor
    func pruneSentReadReceipts(keeping validMessageIDs: Set<String>) -> Int {
        var didMutate = false
        if !pendingPushHandoffAckIDs.isEmpty {
            let beforePending = pendingPushHandoffAckIDs.count
            pendingPushHandoffAckIDs = pendingPushHandoffAckIDs.filter { id in
                conversations.directPeerID(forMessageID: id) != nil
            }
            if pendingPushHandoffAckIDs.count != beforePending {
                didMutate = true
            }
        }
        let threadRecordsRemoved = pruneStaleThreadReadRecords()
        guard !sentReadReceipts.isEmpty else {
            if didMutate { notifyReadStateMutated() }
            return threadRecordsRemoved
        }
        let kept = sentReadReceipts.intersection(validMessageIDs)
        let removed = sentReadReceipts.count - kept.count
        if removed > 0 {
            sentReadReceipts = kept
            withheldReadReceipts.formIntersection(kept)
            didMutate = true
        }
        if didMutate {
            notifyReadStateMutated()
        }
        return removed + threadRecordsRemoved
    }

    /// Drops `ids` from both read sets (stale-receipt pruning).
    @MainActor
    func removeReadReceipts(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var didMutate = false
        for id in ids {
            if sentReadReceipts.remove(id) != nil { didMutate = true }
            if withheldReadReceipts.remove(id) != nil { didMutate = true }
        }
        if didMutate {
            notifyReadStateMutated()
        }
    }
}
