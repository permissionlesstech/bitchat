//
// ChatMediaTransferCoordinator+TrackingAndCleanup.swift
// bitchat
//

import BitFoundation
import BitLogger
import Foundation

extension ChatMediaTransferCoordinator {
    func registerTransfer(transferId: String, messageID: String) {
        transferIdToMessageIDs[transferId, default: []].append(messageID)
        messageIDToTransferId[messageID] = transferId
    }

    func isRegisteredTransfer(_ transferId: String, messageID: String) -> Bool {
        messageIDToTransferId[messageID] == transferId
            && transferIdToMessageIDs[transferId]?.contains(messageID) == true
    }

    func makeTransferID(messageID: String) -> String {
        transferIDFactory(messageID)
    }

    func clearTransferMapping(for messageID: String) {
        guard let transferId = messageIDToTransferId[messageID] else { return }
        clearTransferMapping(
            transferID: transferId,
            messageID: messageID,
            clearCurrentOwner: true
        )
    }

    func clearTransferMapping(
        transferID: String,
        messageID: String,
        clearCurrentOwner: Bool
    ) {
        if clearCurrentOwner,
           messageIDToTransferId[messageID] == transferID {
            messageIDToTransferId.removeValue(forKey: messageID)
        }
        context?.cancelLegacyPrivateMediaConsent(
            transferId: transferID,
            messageID: messageID
        )
        guard var queue = transferIdToMessageIDs[transferID] else { return }

        if !queue.isEmpty {
            if queue.first == messageID {
                queue.removeFirst()
            } else if let index = queue.firstIndex(of: messageID) {
                queue.remove(at: index)
            }
        }

        transferIdToMessageIDs[transferID] = queue.isEmpty ? nil : queue
    }

    /// Returns the message still owned by this exact transfer. Replacement
    /// retries can receive late callbacks from the cancelled predecessor;
    /// those callbacks may clear only their stale queue entry.
    private func currentMessageID(forTransferID transferID: String) -> String? {
        guard let messageID = transferIdToMessageIDs[transferID]?.first else {
            return nil
        }
        guard messageIDToTransferId[messageID] == transferID else {
            clearTransferMapping(
                transferID: transferID,
                messageID: messageID,
                clearCurrentOwner: false
            )
            return nil
        }
        return messageID
    }

    func handleMediaSendFailure(messageID: String, reason: String) {
        pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
        reprobedInitialCapabilityMessageIDs.remove(messageID)
        discardReconnectRetry(
            messageID: messageID,
            cancelActiveTransfer: false
        )
        context?.updateMessageDeliveryStatus(messageID, status: .failed(reason: reason))
        clearTransferMapping(for: messageID)
    }

    func handleTransferEvent(_ event: TransferProgressManager.Event) {
        switch event {
        case .started(let id, let total):
            guard let messageID = currentMessageID(forTransferID: id) else {
                return
            }
            if isReconnectRetryTransfer(id, messageID: messageID) {
                return
            }
            context?.updateMessageDeliveryStatus(messageID, status: .partiallyDelivered(reached: 0, total: total))

        case .updated(let id, let sent, let total):
            guard let messageID = currentMessageID(forTransferID: id) else {
                return
            }
            if isReconnectRetryTransfer(id, messageID: messageID) {
                return
            }
            context?.updateMessageDeliveryStatus(messageID, status: .partiallyDelivered(reached: sent, total: total))

        case .completed(let id, _):
            guard let messageID = currentMessageID(forTransferID: id) else {
                return
            }
            pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
            reprobedInitialCapabilityMessageIDs.remove(messageID)
            let ownsRetainedRecord =
                reconnectRetryRecords[messageID]?.activeTransferID == id
            let retryAfterCompletion = ownsRetainedRecord
                && reconnectRetryRecords[messageID]?.retryAfterCompletion == true
            let deferredTerminalReason = ownsRetainedRecord
                ? reconnectRetryRecords[messageID]?
                    .deferredTerminalFailureReason
                : nil
            if ownsRetainedRecord {
                reconnectRetryRecords[messageID]?.activeTransferID = nil
                reconnectRetryRecords[messageID]?.retryAfterCompletion = false
                reconnectRetryRecords[messageID]?.idleOutcome =
                    .locallyCompleted
                reconnectRetryRecords[messageID]?.createdAt = now()
            }
            context?.updateMessageDeliveryStatus(messageID, status: .sent)
            clearTransferMapping(for: messageID)
            if let deferredTerminalReason {
                terminalizeReconnectRetry(
                    messageID: messageID,
                    reason: deferredTerminalReason
                )
            } else if retryAfterCompletion {
                startReconnectRetry(messageID: messageID)
            } else if ownsRetainedRecord {
                scheduleReconnectRetryExpiry(messageID: messageID)
            }

        case .cancelled(let id, _, _):
            guard let messageID = currentMessageID(forTransferID: id) else {
                return
            }
            pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
            reprobedInitialCapabilityMessageIDs.remove(messageID)
            if isRetainedPrivateMediaTransfer(id, messageID: messageID) {
                finishRetainedTransfer(
                    id,
                    messageID: messageID,
                    outcome: .cancelled,
                    rejectionReason: nil
                )
                return
            }
            discardReconnectRetry(
                messageID: messageID,
                cancelActiveTransfer: false
            )
            clearTransferMapping(for: messageID)
            context?.removeOutgoingMediaMessage(withID: messageID)
        case .rejected(let id, let reason):
            guard let messageID = currentMessageID(forTransferID: id) else {
                return
            }
            // A Noise session replacement can race between MainActor's
            // `.encrypted` policy read and BLEService's `messageQueue` send.
            // Re-enter capability proof resolution once instead of failing
            // the voice note immediately on a transient `.awaitingCapabilityProof`.
            if !isReconnectRetryTransfer(id, messageID: messageID),
               reason == privateMediaCapabilityUnresolvedReason,
               let pending = pendingInitialCapabilityReprobes.removeValue(forKey: messageID),
               reprobedInitialCapabilityMessageIDs.insert(messageID).inserted,
               context?.privateMediaSendPolicy(to: pending.peerID) == .awaitingCapabilityProof {
                discardReconnectRetry(
                    messageID: messageID,
                    cancelActiveTransfer: false
                )
                clearTransferMapping(for: messageID)
                let replacementTransferID = makeTransferID(messageID: messageID)
                registerTransfer(transferId: replacementTransferID, messageID: messageID)
                continuePrivateMediaSend(
                    pending.packet,
                    to: pending.peerID,
                    transferId: replacementTransferID,
                    messageID: messageID,
                    policy: .awaitingCapabilityProof
                )
                return
            }
            pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
            if isRetainedPrivateMediaTransfer(id, messageID: messageID) {
                finishRetainedTransfer(
                    id,
                    messageID: messageID,
                    outcome: .rejected(reason: reason),
                    rejectionReason: reason
                )
                return
            }
            handleMediaSendFailure(messageID: messageID, reason: reason)
        }
    }

    func cleanupLocalFile(forMessage message: BitchatMessage) {
        cleanupLocalFile(
            forMessage: message,
            directions: ["outgoing", "incoming"],
            searchAllCategories: true
        )
    }

    /// `/clear` may cancel an outgoing message before receiver tombstones are
    /// committed. Restrict cleanup to that message's outgoing directory so a
    /// same-name incoming payload cannot be removed prematurely.
    func cleanupOutgoingLocalFile(forMessage message: BitchatMessage) {
        cleanupLocalFile(
            forMessage: message,
            directions: ["outgoing"],
            searchAllCategories: false
        )
    }

    private func cleanupLocalFile(
        forMessage message: BitchatMessage,
        directions: [String],
        searchAllCategories: Bool
    ) {
        if let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content) {
            blossomMediaService.invalidateEncryptedMediaCache(for: descriptor)
            return
        }
        let categories: [MimeType.Category] = [.audio, .image, .file]
        guard let category = categories.first(where: { message.content.hasPrefix($0.messagePrefix) }),
              let rawFilename = String(message.content.dropFirst(category.messagePrefix.count)).trimmedOrNilIfEmpty,
              let base = try? applicationFilesDirectory(),
              let safeFilename = (rawFilename as NSString).lastPathComponent.nilIfEmpty,
              safeFilename != ".",
              safeFilename != ".." else {
            return
        }

        let targetCategories = searchAllCategories ? categories : [category]
        let subdirs = targetCategories.flatMap { category in
            directions.map { "\(category.mediaDir)/\($0)" }
        }
        for subdir in subdirs {
            let target = base.appendingPathComponent(subdir, isDirectory: true).appendingPathComponent(safeFilename)
            guard target.path.hasPrefix(base.path) else { continue }

            guard FileManager.default.fileExists(atPath: target.path) else {
                continue
            }
            guard let values = try? target.resourceValues(
                forKeys: [.isRegularFileKey]
            ),
            values.isRegularFile == true else {
                SecureLogger.warning(
                    "Refusing to cleanup non-file media target \(safeFilename)",
                    category: .media
                )
                continue
            }
            do {
                purgeImageCache(target)
                try FileManager.default.removeItem(at: target)
                purgeImageCache(target)
            } catch CocoaError.fileNoSuchFile {
                continue
            } catch {
                SecureLogger.error("Failed to cleanup \(safeFilename): \(error)", category: .media)
            }
        }
    }

    func cancelMediaSend(messageID: String) {
        cancelAllMediaSendOwners(messageID: messageID)
        context?.removeOutgoingMediaMessage(withID: messageID)
    }

    /// Lets `/clear` cancel send ownership without implicitly deciding which
    /// bubbles/files its deletion transaction may remove. Returns the terminal
    /// failure reason when an in-flight or unconfirmed retained send was
    /// stopped, so any kept bubble does not remain stuck in `.sending`.
    @discardableResult
    func cancelMediaTransferForConversationClear(messageID: String) -> String? {
        let cancelledFailureReason: String?
        if let record = reconnectRetryRecords[messageID] {
            if case .locallyCompleted = record.idleOutcome,
               record.activeTransferID == nil {
                cancelledFailureReason = nil
            } else {
                cancelledFailureReason = expiryFailureReason(for: record)
            }
        } else if messageIDToTransferId[messageID] != nil
                    || pendingInitialCapabilityReprobes[messageID] != nil {
            cancelledFailureReason = privateMediaNotDeliveredReason
        } else {
            cancelledFailureReason = nil
        }
        cancelAllMediaSendOwners(messageID: messageID)
        return cancelledFailureReason
    }

    func deleteMediaMessage(messageID: String) {
        // Stop every exact sender owner before the durable receiver commit.
        // Otherwise a retained retry or admitted legacy send could transmit
        // after the bubble and payload have been deleted.
        cancelAllMediaSendOwners(messageID: messageID)

        guard let context else { return }
        guard context.requiresPrivateMediaTombstone(
            messageID: messageID
        ) else {
            finishMediaDeletion(
                messageID: messageID,
                receiverJournalOwnsPayload: false
            )
            return
        }

        let generation = deletionGeneration
        context.persistDeletedPrivateMedia(
            messageIDs: [messageID]
        ) { [weak self] persisted in
            guard let self,
                  let context = self.context,
                  self.deletionGeneration == generation else {
                return
            }
            guard persisted else {
                SecureLogger.error(
                    "Refusing to delete private media without a durable tombstone id=\(messageID.prefix(12))…",
                    category: .media
                )
                context.notifyMediaDeletionRefused(
                    messageID: messageID
                )
                return
            }
            self.finishMediaDeletion(
                messageID: messageID,
                receiverJournalOwnsPayload: true
            )
        }
    }

    private func finishMediaDeletion(
        messageID: String,
        receiverJournalOwnsPayload: Bool
    ) {
        if receiverJournalOwnsPayload {
            // The journal already owns the exact path. A basename cleanup here
            // could delete a different arrival that reused it after unlink.
            context?.removeMessage(withID: messageID, cleanupFile: false)
        } else {
            context?.removeUntombstonedMediaMessage(withID: messageID)
        }
    }

    func cancelAllMediaSendOwners(messageID: String) {
        pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
        reprobedInitialCapabilityMessageIDs.remove(messageID)
        // This releases the retained packet and expiry/retry owner. When its
        // exact active transfer still owns the mapping, it cancels that owner
        // before any deletion persistence or UI mutation can proceed.
        discardReconnectRetry(
            messageID: messageID,
            cancelActiveTransfer: true
        )
        // In particular, an approved legacy send may still be waiting on
        // BLEService.messageQueue. Its admission must be canceled before the
        // mapping/consent owner is released.
        if let transferId = messageIDToTransferId[messageID] {
            remoteUploadTasks.removeValue(forKey: transferId)?.task.cancel()
            if transferIdToMessageIDs[transferId]?.first == messageID {
                context?.cancelTransfer(transferId)
            }
        }
        clearTransferMapping(for: messageID)
    }
}
