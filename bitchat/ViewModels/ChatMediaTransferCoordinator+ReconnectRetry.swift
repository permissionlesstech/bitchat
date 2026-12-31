import BitFoundation
import BitLogger
import Foundation

struct PrivateMediaReconnectRetryRecord {
    let messageID: String
    let peerID: PeerID
    let packet: BitchatFilePacket
    var receiptSessionGeneration: UUID
    var createdAt: Date
    var retryCount: Int
    var activeTransferID: String?
    var hasCompletedLocalTransmission: Bool
    var retryAfterCompletion: Bool
    var idleOutcome: PrivateMediaReconnectRetryIdleOutcome
    var deferredTerminalFailureReason: String?
    var expiryToken: UUID?

    var retainedBytes: Int {
        packet.content.count
    }
}

enum PrivateMediaReconnectRetryIdleOutcome {
    case none
    case locallyCompleted
    case cancelled
    case rejected(reason: String)
}

struct PrivateMediaReconnectRetryCandidate {
    let messageID: String
    /// The receipt-capable Noise generation that owned this record when the
    /// reconnect/authentication event captured it.
    let receiptSessionGeneration: UUID
}

extension ChatMediaTransferCoordinator {
    func reconnectRetryCandidates(
        for peerID: PeerID,
        limit: Int?
    ) -> [PrivateMediaReconnectRetryCandidate] {
        let records = reconnectRetryRecords.values
            .filter {
                $0.peerID == peerID
                    && $0.retryCount
                        < reconnectRetryLimits.maxRetriesPerMessage
            }
            .sorted {
                if $0.createdAt == $1.createdAt {
                    return $0.messageID < $1.messageID
                }
                return $0.createdAt < $1.createdAt
            }
        let selected: ArraySlice<PrivateMediaReconnectRetryRecord>
        if let limit {
            selected = records.prefix(max(0, limit))
        } else {
            selected = records[...]
        }
        return selected.map {
            PrivateMediaReconnectRetryCandidate(
                messageID: $0.messageID,
                receiptSessionGeneration: $0.receiptSessionGeneration
            )
        }
    }

    func resolveReconnectRetries(
        for peerID: PeerID,
        replacingActiveTransfer: Bool
    ) {
        pruneExpiredReconnectRetries()
        let normalizedPeerID = peerID.toShort()
        let candidates: [PrivateMediaReconnectRetryCandidate]
        if let pending = peersResolvingReconnectRetry[normalizedPeerID] {
            // Authentication is the only event that may supersede a raw-link
            // resolution; duplicate callbacks add no new proof.
            guard replacingActiveTransfer,
                  !pending.replacingActiveTransfer else {
                return
            }
            candidates = reconnectRetryCandidates(
                for: normalizedPeerID,
                limit: nil
            )
        } else {
            candidates = reconnectRetryCandidates(
                for: normalizedPeerID,
                limit: replacingActiveTransfer
                    ? nil
                    : max(
                        0,
                        reconnectRetryLimits.maxRetriesPerReconnect
                    )
            )
        }
        guard !candidates.isEmpty, let context else { return }

        let resolutionID = UUID()
        peersResolvingReconnectRetry[normalizedPeerID] = (
            id: resolutionID,
            replacingActiveTransfer: replacingActiveTransfer,
            candidates: candidates
        )
        context.resolvePrivateMediaSendPolicy(
            to: normalizedPeerID
        ) { [weak self] policy in
            guard let self,
                  let context = self.context,
                  let pending =
                    self.peersResolvingReconnectRetry[normalizedPeerID],
                  pending.id == resolutionID else {
                return
            }
            self.peersResolvingReconnectRetry.removeValue(
                forKey: normalizedPeerID
            )
            guard policy == .encrypted,
                  let provenGeneration = context
                    .authenticatedPrivateMediaReceiptSessionGeneration(
                        to: normalizedPeerID
                    ) else {
                self.terminalizeUnavailableCapabilityProof(
                    pending.candidates,
                    for: normalizedPeerID
                )
                return
            }
            self.scheduleReconnectRetries(
                pending.candidates,
                for: normalizedPeerID,
                replacingActiveTransfer:
                    pending.replacingActiveTransfer,
                provenGeneration: provenGeneration
            )
        }
    }

    func retainForReconnectRetryIfEligible(
        _ packet: BitchatFilePacket,
        peerID: PeerID,
        messageID: String,
        activeTransferID: String
    ) {
        let normalizedPeerID = peerID.toShort()
        guard let context,
              let receiptSessionGeneration = context
                .authenticatedPrivateMediaReceiptSessionGeneration(
                    to: normalizedPeerID
                ),
              reconnectRetryLimits.maxRetainedPackets > 0,
              reconnectRetryLimits.maxRetainedBytes > 0,
              reconnectRetryLimits.maxRetriesPerMessage > 0,
              packet.content.count
                <= reconnectRetryLimits.maxRetainedBytes,
              PrivateMediaMessageIdentity.isStableID(messageID),
              PrivateMediaMessageIdentity.stableID(
                for: packet,
                senderPeerID: context.myPeerID,
                recipientPeerID: normalizedPeerID
              ) == messageID else {
            return
        }

        pruneExpiredReconnectRetries()
        if var existing = reconnectRetryRecords[messageID] {
            cancelReconnectRetryExpiry(messageID: messageID)
            existing.receiptSessionGeneration = receiptSessionGeneration
            existing.createdAt = now()
            existing.activeTransferID = activeTransferID
            existing.hasCompletedLocalTransmission = false
            existing.retryAfterCompletion = false
            existing.idleOutcome = .none
            existing.deferredTerminalFailureReason = nil
            existing.expiryToken = nil
            reconnectRetryRecords[messageID] = existing
            return
        }

        makeReconnectRetryCapacity(for: packet.content.count)
        guard reconnectRetryRecords.count
                < reconnectRetryLimits.maxRetainedPackets,
              retainedReconnectRetryBytes + packet.content.count
                <= reconnectRetryLimits.maxRetainedBytes else {
            SecureLogger.debug(
                "Private media retry retention full; sending once id=\(messageID.prefix(12))…",
                category: .media
            )
            return
        }

        reconnectRetryRecords[messageID] =
            PrivateMediaReconnectRetryRecord(
                messageID: messageID,
                peerID: normalizedPeerID,
                packet: packet,
                receiptSessionGeneration: receiptSessionGeneration,
                createdAt: now(),
                retryCount: 0,
                activeTransferID: activeTransferID,
                hasCompletedLocalTransmission: false,
                retryAfterCompletion: false,
                idleOutcome: .none,
                deferredTerminalFailureReason: nil,
                expiryToken: nil
            )
    }

    func terminalizeUnavailableCapabilityProof(
        _ candidates: [PrivateMediaReconnectRetryCandidate],
        for peerID: PeerID
    ) {
        let reason = privateMediaCapabilityUnresolvedReason
        for candidate in candidates {
            guard var record =
                    reconnectRetryRecords[candidate.messageID],
                  record.peerID == peerID,
                  record.receiptSessionGeneration
                    == candidate.receiptSessionGeneration else {
                continue
            }
            if record.activeTransferID != nil {
                // The original transport owner can still produce a valid
                // remote receipt. Defer failure until it releases ownership.
                record.deferredTerminalFailureReason = reason
                reconnectRetryRecords[candidate.messageID] = record
            } else {
                terminalizeReconnectRetry(
                    messageID: candidate.messageID,
                    reason: reason
                )
            }
        }
    }

    func scheduleReconnectRetries(
        _ candidates: [PrivateMediaReconnectRetryCandidate],
        for peerID: PeerID,
        replacingActiveTransfer: Bool,
        provenGeneration: UUID
    ) {
        pruneExpiredReconnectRetries()

        var scheduledCount = 0
        let limit = max(
            0,
            reconnectRetryLimits.maxRetriesPerReconnect
        )
        for candidate in candidates {
            guard scheduledCount < limit else { break }
            let messageID = candidate.messageID
            guard var record = reconnectRetryRecords[messageID],
                  record.peerID == peerID,
                  record.receiptSessionGeneration
                    == candidate.receiptSessionGeneration,
                  record.retryCount
                    < reconnectRetryLimits.maxRetriesPerMessage else {
                continue
            }
            if record.deferredTerminalFailureReason != nil {
                record.deferredTerminalFailureReason = nil
                reconnectRetryRecords[messageID] = record
            }
            if replacingActiveTransfer,
               candidate.receiptSessionGeneration == provenGeneration {
                continue
            }
            if record.activeTransferID != nil {
                if replacingActiveTransfer {
                    if replaceActiveTransferAfterAuthentication(
                        messageID: messageID
                    ) {
                        scheduledCount += 1
                    }
                    continue
                }
                // Arm one retry after the current transfer drains. Duplicate
                // reconnect callbacks cannot chain more work.
                if record.retryCount == 0 {
                    record.retryAfterCompletion = true
                    reconnectRetryRecords[messageID] = record
                    scheduledCount += 1
                }
            } else if startReconnectRetry(messageID: messageID) {
                scheduledCount += 1
            }
        }
    }

    @discardableResult
    func replaceActiveTransferAfterAuthentication(
        messageID: String
    ) -> Bool {
        guard var record = reconnectRetryRecords[messageID],
              let staleTransferID = record.activeTransferID,
              record.retryCount
                < reconnectRetryLimits.maxRetriesPerMessage else {
            return false
        }
        record.activeTransferID = nil
        record.retryAfterCompletion = false
        record.createdAt = now()
        reconnectRetryRecords[messageID] = record

        if messageIDToTransferId[messageID] == staleTransferID {
            clearTransferMapping(for: messageID)
        }
        context?.cancelTransfer(staleTransferID)
        return startReconnectRetry(messageID: messageID)
    }

    @discardableResult
    func startReconnectRetry(messageID: String) -> Bool {
        pruneExpiredReconnectRetries()
        guard var record = reconnectRetryRecords[messageID],
              record.activeTransferID == nil,
              record.retryCount
                < reconnectRetryLimits.maxRetriesPerMessage else {
            return false
        }
        guard let context,
              context.privateMediaSendPolicy(to: record.peerID)
                == .encrypted,
              let receiptSessionGeneration = context
                .authenticatedPrivateMediaReceiptSessionGeneration(
                    to: record.peerID
                ) else {
            terminalizeReconnectRetry(
                messageID: messageID,
                reason: privateMediaCapabilityUnresolvedReason
            )
            return false
        }

        cancelReconnectRetryExpiry(messageID: messageID)
        let transferID = makeTransferID(messageID: messageID)
        record.retryCount += 1
        record.receiptSessionGeneration = receiptSessionGeneration
        record.activeTransferID = transferID
        record.retryAfterCompletion = false
        record.idleOutcome = .none
        record.deferredTerminalFailureReason = nil
        record.expiryToken = nil
        reconnectRetryRecords[messageID] = record
        registerTransfer(
            transferId: transferID,
            messageID: messageID
        )

        SecureLogger.debug(
            "🔄 Retrying private media after reconnect id=\(messageID.prefix(12))… attempt=\(record.retryCount)",
            category: .media
        )
        context.sendFilePrivateReceiptRetry(
            record.packet,
            to: record.peerID,
            transferId: transferID
        )
        return true
    }

    func finishRetainedTransfer(
        _ transferID: String,
        messageID: String,
        outcome: PrivateMediaReconnectRetryIdleOutcome,
        rejectionReason: String?
    ) {
        guard var record = reconnectRetryRecords[messageID],
              record.activeTransferID == transferID else {
            return
        }
        let retryAfterCompletion = record.retryAfterCompletion
        let deferredTerminalReason =
            record.deferredTerminalFailureReason
        record.activeTransferID = nil
        record.retryAfterCompletion = false
        record.idleOutcome = outcome
        record.createdAt = now()
        reconnectRetryRecords[messageID] = record
        clearTransferMapping(for: messageID)

        if let deferredTerminalReason {
            terminalizeReconnectRetry(
                messageID: messageID,
                reason: deferredTerminalReason
            )
        } else if retryAfterCompletion {
            startReconnectRetry(messageID: messageID)
        } else if record.retryCount
                    >= reconnectRetryLimits.maxRetriesPerMessage {
            terminalizeReconnectRetry(
                messageID: messageID,
                reason: rejectionReason
                    ?? privateMediaNotDeliveredReason
            )
        } else {
            scheduleReconnectRetryExpiry(messageID: messageID)
        }

        if let rejectionReason {
            SecureLogger.debug(
                "Private media retry rejected id=\(messageID.prefix(12))…: \(rejectionReason)",
                category: .media
            )
        }
    }

    func isReconnectRetryTransfer(
        _ transferID: String,
        messageID: String
    ) -> Bool {
        guard let record = reconnectRetryRecords[messageID] else {
            return false
        }
        return record.retryCount > 0
            && record.activeTransferID == transferID
    }

    func isRetainedPrivateMediaTransfer(
        _ transferID: String,
        messageID: String
    ) -> Bool {
        reconnectRetryRecords[messageID]?.activeTransferID
            == transferID
    }

    func discardReconnectRetry(
        messageID: String,
        cancelActiveTransfer: Bool
    ) {
        cancelReconnectRetryExpiry(messageID: messageID)
        guard let record =
                reconnectRetryRecords.removeValue(forKey: messageID) else {
            return
        }
        guard cancelActiveTransfer,
              let transferID = record.activeTransferID,
              messageIDToTransferId[messageID] == transferID else {
            return
        }
        // Release ownership before cancellation so its late callback cannot
        // remove a remotely confirmed row.
        clearTransferMapping(for: messageID)
        context?.cancelTransfer(transferID)
    }

    func pruneExpiredReconnectRetries() {
        let current = now()
        let lifetime = max(
            0,
            reconnectRetryLimits.retentionSeconds
        )
        let expiredMessageIDs: [String] =
            reconnectRetryRecords.values.compactMap { record in
                guard record.activeTransferID == nil,
                      current.timeIntervalSince(record.createdAt)
                        >= lifetime else {
                    return nil
                }
                return record.messageID
            }
        for messageID in expiredMessageIDs {
            guard let record = reconnectRetryRecords[messageID],
                  record.activeTransferID == nil else {
                continue
            }
            terminalizeReconnectRetry(
                messageID: messageID,
                reason: expiryFailureReason(for: record)
            )
        }
    }

    func makeReconnectRetryCapacity(for incomingBytes: Int) {
        while reconnectRetryRecords.count
                >= reconnectRetryLimits.maxRetainedPackets
            || retainedReconnectRetryBytes + incomingBytes
                > reconnectRetryLimits.maxRetainedBytes {
            guard let victim = reconnectRetryRecords.values
                .filter({ $0.activeTransferID == nil })
                .min(by: {
                    if $0.createdAt == $1.createdAt {
                        return $0.messageID < $1.messageID
                    }
                    return $0.createdAt < $1.createdAt
                }) else {
                return
            }
            terminalizeReconnectRetry(
                messageID: victim.messageID,
                reason: expiryFailureReason(for: victim)
            )
        }
    }

    var privateMediaNotDeliveredReason: String {
        String(
            localized: "content.delivery.reason.not_delivered",
            defaultValue: "Not delivered",
            comment: "Failure reason shown when a private media transfer could not finish"
        )
    }

    var privateMediaCapabilityUnresolvedReason: String {
        String(
            localized:
                "content.delivery.reason.private_media_capability_unresolved",
            defaultValue: "Could not confirm encrypted media support",
            comment: "Failure reason when private-media capability negotiation did not resolve"
        )
    }

    var privateMediaDeliveryUnconfirmedReason: String {
        String(
            localized:
                "content.delivery.reason.private_media_delivery_unconfirmed",
            defaultValue: "Delivery could not be confirmed",
            comment: "Failure reason when private media left this device but no delivery receipt arrived"
        )
    }

    func expiryFailureReason(
        for record: PrivateMediaReconnectRetryRecord
    ) -> String {
        switch record.idleOutcome {
        case .locallyCompleted:
            return privateMediaDeliveryUnconfirmedReason
        case .rejected(let reason):
            return reason
        case .none, .cancelled:
            return privateMediaNotDeliveredReason
        }
    }

    func terminalizeReconnectRetry(
        messageID: String,
        reason: String
    ) {
        guard let record = reconnectRetryRecords[messageID],
              record.activeTransferID == nil else {
            return
        }
        cancelReconnectRetryExpiry(messageID: messageID)
        guard reconnectRetryRecords.removeValue(forKey: messageID) != nil else {
            return
        }
        pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
        reprobedInitialCapabilityMessageIDs.remove(messageID)
        context?.updateMessageDeliveryStatus(
            messageID,
            status: .failed(reason: reason)
        )
    }

    func scheduleReconnectRetryExpiry(messageID: String) {
        guard var record = reconnectRetryRecords[messageID],
              record.activeTransferID == nil else {
            return
        }
        cancelReconnectRetryExpiry(messageID: messageID)

        let lifetime = max(
            0,
            reconnectRetryLimits.retentionSeconds
        )
        let elapsed = max(
            0,
            now().timeIntervalSince(record.createdAt)
        )
        let delay = max(0, lifetime - elapsed)
        let token = UUID()
        record.expiryToken = token
        reconnectRetryRecords[messageID] = record

        let nanoseconds = UInt64(
            min(
                delay,
                TimeInterval(UInt64.max) / 1_000_000_000
            ) * 1_000_000_000
        )
        reconnectRetryExpiryTasks[messageID] = Task { @MainActor [weak self] in
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled,
                  let self,
                  self.context != nil,
                  let current =
                    self.reconnectRetryRecords[messageID],
                  current.activeTransferID == nil,
                  current.expiryToken == token else {
                return
            }
            self.terminalizeReconnectRetry(
                messageID: messageID,
                reason: self.expiryFailureReason(for: current)
            )
        }
    }

    func cancelReconnectRetryExpiry(messageID: String) {
        reconnectRetryExpiryTasks.removeValue(
            forKey: messageID
        )?.cancel()
        if reconnectRetryRecords[messageID]?.expiryToken != nil {
            reconnectRetryRecords[messageID]?.expiryToken = nil
        }
    }

    nonisolated static func makeApplicationFilesDirectory(
        in baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        try BLEIncomingFileStore.createMediaDirectoryTree(
            in: baseDirectory,
            fileManager: fileManager
        )
    }

    func applicationFilesDirectory() throws -> URL {
        try Self.makeApplicationFilesDirectory()
    }
}
