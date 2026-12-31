//
// ChatMediaTransferCoordinator+PrivateDelivery.swift
// bitchat
//

import BitFoundation
import Foundation

extension ChatMediaTransferCoordinator {
    func enqueueMediaMessage(
        content: String,
        targetPeer: PeerID?,
        messageID: String? = nil
    ) -> BitchatMessage {
        let timestamp = Date()
        guard let context else {
            return BitchatMessage(
                id: messageID,
                sender: "",
                content: content,
                timestamp: timestamp,
                isRelay: false,
                originalSender: nil,
                isPrivate: targetPeer != nil,
                recipientNickname: nil,
                senderPeerID: nil,
                deliveryStatus: .sending
            )
        }
        let message: BitchatMessage

        if let peerID = targetPeer {
            message = BitchatMessage(
                id: messageID,
                sender: context.nickname,
                content: content,
                timestamp: timestamp,
                isRelay: false,
                originalSender: nil,
                isPrivate: true,
                recipientNickname: context.nicknameForPeer(peerID),
                senderPeerID: context.myPeerID,
                deliveryStatus: .sending
            )
            context.appendPrivateMessage(message, to: peerID)
        } else {
            // Public binary media is always a BLE mesh broadcast; never
            // re-label it with a geohash identity or append it to a location
            // channel if the user switched tabs/channels during processing.
            message = BitchatMessage(
                sender: context.nickname,
                content: content,
                timestamp: timestamp,
                isRelay: false,
                originalSender: nil,
                isPrivate: false,
                recipientNickname: nil,
                senderPeerID: context.myPeerID,
                deliveryStatus: .sending
            )
            context.appendPublicMessage(message, to: .mesh)
            // Private messages never pass the public pipeline, so only the
            // public row needs a content-window key.
            let key = PublicMessagePipeline.contentKey(
                for: message,
                normalizedContent: context.normalizedContentKey(message.content),
                in: .mesh
            )
            context.recordContentKey(key, timestamp: timestamp)
        }

        return message
    }

    func beginPrivateMediaSend(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        messageID: String
    ) {
        guard let context else { return }
        guard !isInactiveGroup(peerID) else {
            abortInactiveGroupTransfer(peerID: peerID, messageID: messageID)
            return
        }
        // Groups and remote (non-BLE-reachable) 1:1 DMs upload AES-256-GCM
        // encrypted blobs to Blossom and transmit the key+hash descriptor
        // inside the E2EE Nostr / GroupCrypto message envelope.
        if startRemoteMediaIfRoutable(packet, to: peerID, transferId: transferId, messageID: messageID) {
            return
        }

        if peerID.isGroup {
            // Offline/no-Nostr group: only mark sent when a live BLE PTT burst
            // actually streamed to reachable group members; classic recordings
            // and photos must surface an honest failure instead of `.sent`.
            let isAudio = (packet.mimeType ?? "").lowercased().hasPrefix("audio/")
            let streamedLive = ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: packet.fileName ?? "") != nil
            if isAudio, streamedLive {
                context.updateMessageDeliveryStatus(messageID, status: .sent)
            } else {
                handleMediaSendFailure(
                    messageID: messageID,
                    reason: isAudio
                        ? String(
                            localized: "content.delivery.reason.voice_send_failed",
                            comment: "Failure reason shown when a voice note could not be sent"
                        )
                        : String(
                            localized: "content.delivery.reason.group_media_offline",
                            defaultValue: "Connect to the internet to send photos in groups",
                            comment: "Failure reason when sending a photo to a group without internet"
                        )
                )
            }
            return
        }

        continuePrivateMediaSend(
            packet,
            to: peerID,
            transferId: transferId,
            messageID: messageID,
            policy: context.privateMediaSendPolicy(to: peerID)
        )
    }

    private func startRemoteMediaIfRoutable(
        _ packet: BitchatFilePacket, to peerID: PeerID, transferId: String, messageID: String
    ) -> Bool {
        guard let context,
              peerID.isGroup || !context.isPeerBLEMediaReachable(peerID),
              let identity = context.currentNostrIdentityForMedia(to: peerID) else { return false }
        sendEncryptedRemoteMedia(
            packet, to: peerID, transferId: transferId,
            placeholderMessageID: messageID, senderIdentity: identity
        )
        return true
    }

    private func sendEncryptedRemoteMedia(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        placeholderMessageID: String,
        senderIdentity: NostrIdentity
    ) {
        let plaintext = packet.content
        let mimeType = packet.mimeType ?? "application/octet-stream"
        let fileName = packet.fileName ?? (mimeType.lowercased().hasPrefix("audio/") ? "voice.m4a" : "photo.jpg")
        let barrier = imagePreparationBarrier
        let generation = barrier.currentGeneration
        let blossomMediaService = self.blossomMediaService
        // Claim the decrypted cache before the upload starts, so a wipe or a
        // RAM-only clear during the upload also stops the plaintext write.
        let cacheClaim = blossomMediaService.claimCacheForOutgoingMedia()

        let uploadID = UUID()
        remoteUploadTasks[transferId]?.task.cancel()
        activeAsyncTransferTaskCount += 1
        remoteUploadTasks[transferId] = (
            id: uploadID,
            task: Task { @MainActor [weak self] in
                defer {
                    blossomMediaService.releaseCacheClaim(cacheClaim)
                    self?.finishAsyncTransferTask()
                    if self?.remoteUploadTasks[transferId]?.id == uploadID {
                        self?.remoteUploadTasks.removeValue(forKey: transferId)
                    }
                }
                // Validate transfer ownership synchronously so a strong
                // reference to `self` is never held across the async upload.
                let shouldUpload: Bool = {
                    guard !Task.isCancelled,
                          let self,
                          self.context != nil,
                          barrier.isCurrent(generation),
                          self.isRegisteredTransfer(transferId, messageID: placeholderMessageID) else {
                        return false
                    }
                    if self.isInactiveGroup(peerID) {
                        self.abortInactiveGroupTransfer(
                            peerID: peerID,
                            messageID: placeholderMessageID
                        )
                        return false
                    }
                    return true
                }()
                guard shouldUpload else { return }

                do {
                    let descriptor = try await blossomMediaService.uploadEncryptedBlob(
                        plaintext: plaintext,
                        mimeType: mimeType,
                        fileName: fileName,
                        senderIdentity: senderIdentity
                    )
                    guard !Task.isCancelled,
                          let self,
                          let context = self.context,
                          barrier.isCurrent(generation),
                          self.isRegisteredTransfer(transferId, messageID: placeholderMessageID) else {
                        return
                    }
                    guard !self.isInactiveGroup(peerID) else {
                        self.abortInactiveGroupTransfer(
                            peerID: peerID,
                            messageID: placeholderMessageID
                        )
                        return
                    }
                    let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
                    // Only cache the decrypted plaintext once transfer ownership is
                    // still live and the marker is about to enter the timeline, so
                    // canceled uploads or `/clear` never leave orphaned files. The
                    // claim skips the write if a wipe or RAM-only clear ran during
                    // the upload; the send itself still goes out.
                    _ = blossomMediaService.precacheDecryptedFile(
                        plaintext: plaintext,
                        descriptor: descriptor,
                        allowDiskCache: context.allowsEncryptedMediaDiskCache(for: peerID),
                        claim: cacheClaim
                    )
                    // Swap out the temporary local placeholder with the real
                    // encrypted marker message so it travels through NIP-17 /
                    // GroupCrypto, durable outbox, encrypted history, and linked devices.
                    self.clearTransferMapping(for: placeholderMessageID)
                    context.removeOutgoingMediaMessage(withID: placeholderMessageID)
                    context.sendRemoteEncryptedMediaMarker(marker, to: peerID)
                } catch {
                    guard !Task.isCancelled,
                          let self,
                          let context = self.context,
                          barrier.isCurrent(generation),
                          self.isRegisteredTransfer(transferId, messageID: placeholderMessageID) else {
                        return
                    }
                    guard !self.isInactiveGroup(peerID) else {
                        self.abortInactiveGroupTransfer(
                            peerID: peerID,
                            messageID: placeholderMessageID
                        )
                        return
                    }
                    // No descriptor has left this device. If this same DM now has
                    // an encrypted mesh path, the original placeholder can finish
                    // there without publishing a second chat message.
                    if peerID.prefix == .empty, context.isPeerBLEMediaReachable(peerID),
                       context.privateMediaSendPolicy(to: peerID) == .encrypted {
                        self.continuePrivateMediaSend(
                            packet, to: peerID, transferId: transferId,
                            messageID: placeholderMessageID, policy: .encrypted
                        )
                        return
                    }
                    let streamedLive = ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: fileName) != nil
                    if peerID.isGroup, mimeType.lowercased().hasPrefix("audio/"), streamedLive {
                        // Live mesh voice burst already streamed to nearby group members; keep replayable.
                        self.clearTransferMapping(for: placeholderMessageID)
                        context.updateMessageDeliveryStatus(placeholderMessageID, status: .sent)
                        return
                    }
                    self.handleMediaSendFailure(
                        messageID: placeholderMessageID,
                        reason: error.localizedDescription
                    )
                }
            }
        )
    }

    func continuePrivateMediaSend(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        messageID: String,
        policy: PrivateMediaSendPolicy
    ) {
        guard let context else { return }
        switch policy {
        case .encrypted:
            if !reprobedInitialCapabilityMessageIDs.contains(messageID) {
                pendingInitialCapabilityReprobes[messageID] = (packet: packet, peerID: peerID)
            }
            retainForReconnectRetryIfEligible(
                packet,
                peerID: peerID,
                messageID: messageID,
                activeTransferID: transferId
            )
            // Band 2: opportunistically upgrade private media >= 16 KiB to
            // authenticated P2P Wi-Fi (AWDL / Bonjour) when the peer
            // advertises `.wifiBulk`, transparently falling back to BLE on
            // decline, timeout, or link error.
            let wifiBulk = WiFiBulkTransferService.shared
            if wifiBulk.shouldAttemptBulkUpgrade(for: packet, to: peerID),
               wifiBulk.startBulkSend(
                   packet,
                   to: peerID,
                   transferID: transferId,
                   onFallbackToBLE: { [weak self] in
                       guard let self,
                             let context = self.context,
                             self.isRegisteredTransfer(transferId, messageID: messageID) else {
                           return
                       }
                       context.sendFilePrivate(
                           packet,
                           to: peerID,
                           transferId: transferId,
                           allowLegacyFallback: false
                       )
                   }
               ) {
                return
            }
            context.sendFilePrivate(
                packet,
                to: peerID,
                transferId: transferId,
                allowLegacyFallback: false
            )

        case .awaitingCapabilityProof:
            context.resolvePrivateMediaSendPolicy(to: peerID) { [weak self] resolvedPolicy in
                guard let self,
                      self.context != nil,
                      self.isRegisteredTransfer(transferId, messageID: messageID) else {
                    return
                }
                // The link can drop while capability negotiation is pending.
                // No file bytes have been handed to BLE at this point.
                if self.startRemoteMediaIfRoutable(packet, to: peerID, transferId: transferId, messageID: messageID) {
                    return
                }
                guard resolvedPolicy != .awaitingCapabilityProof else {
                    self.handleMediaSendFailure(
                        messageID: messageID,
                        reason: String(
                            localized: "content.delivery.reason.private_media_capability_unresolved",
                            defaultValue: "Could not confirm encrypted media support",
                            comment: "Failure reason when private-media capability negotiation did not resolve"
                        )
                    )
                    return
                }
                self.continuePrivateMediaSend(
                    packet,
                    to: peerID,
                    transferId: transferId,
                    messageID: messageID,
                    policy: resolvedPolicy
                )
            }

        case .legacyRequiresConsent:
            context.requestLegacyPrivateMediaConsent(
                for: peerID,
                transferId: transferId,
                messageID: messageID
            ) { [weak self] approved in
                guard let self, let context = self.context else { return }
                // Consent belongs to this exact placeholder/transfer. A late
                // dialog callback after cancel/delete must never resurrect it.
                guard self.messageIDToTransferId[messageID] == transferId,
                      self.transferIdToMessageIDs[transferId]?.contains(messageID) == true else {
                    return
                }
                guard approved else {
                    self.handleMediaSendFailure(
                        messageID: messageID,
                        reason: String(
                            localized: "content.delivery.reason.legacy_media_declined",
                            defaultValue: "Not sent without end-to-end encryption",
                            comment: "Failure reason after declining the warning for a legacy clear private-media send"
                        )
                    )
                    return
                }
                context.sendFilePrivate(
                    packet,
                    to: peerID,
                    transferId: transferId,
                    allowLegacyFallback: true
                )
            }

        case .blockedDowngrade:
            handleMediaSendFailure(
                messageID: messageID,
                reason: String(
                    localized: "content.delivery.reason.private_media_downgrade_blocked",
                    defaultValue: "Encrypted media required; ask this contact to upgrade",
                    comment: "Failure reason when a peer that previously supported encrypted media appears to downgrade"
                )
            )
        }
    }


    /// A raw link callback can arrive before the replacement Noise session
    /// proves its capabilities. Resolve against the exact session before
    /// releasing any retained bytes into a whole-file retry.
    func peerDidReconnect(_ peerID: PeerID) {
        resolveReconnectRetries(
            for: peerID,
            replacingActiveTransfer: false
        )
    }

    /// Authentication supersedes a raw-connect resolution that may still
    /// refer to the cached generation and replaces only stale active sends.
    func peerDidAuthenticate(_ peerID: PeerID) {
        resolveReconnectRetries(
            for: peerID,
            replacingActiveTransfer: true
        )
    }

    /// A policy resolution's completion can be dropped entirely when the
    /// transport tears down mid-flight (BLEService's queue guards on a
    /// deallocated self), which would leave the pending entry blocking every
    /// future resolution for this peer. Disconnection invalidates the
    /// resolution's premise anyway, so drop it; retained records stay and the
    /// next reconnect starts a fresh resolution.
    func peerDidDisconnect(_ peerID: PeerID) {
        peersResolvingReconnectRetry.removeValue(forKey: peerID.toShort())
    }

    /// Local fragment completion is not proof that the recipient reconstructed
    /// the file. Only a remote delivery/read receipt releases retry ownership.
    func confirmPrivateMediaDelivery(messageID: String) {
        guard PrivateMediaMessageIdentity.isStableID(messageID) else {
            return
        }
        pendingInitialCapabilityReprobes.removeValue(forKey: messageID)
        reprobedInitialCapabilityMessageIDs.remove(messageID)
        discardReconnectRetry(
            messageID: messageID,
            cancelActiveTransfer: true
        )
    }

    /// Deterministic clock seam for focused tests. Production records also own
    /// wall-clock expiry tasks.
    func _test_expireReconnectRetries() {
        pruneExpiredReconnectRetries()
    }

    /// Invalidates in-flight unqueued image preparation and waits for detached
    /// writers so local media wipes cannot race with outgoing image writes.
    func cancelPendingImagePreparation() {
        pendingImageWriteBarrier.invalidateAndWait()
    }

    /// Invalidates detached preparation work and cancels every transfer that
    /// reached the transport. Closing image-preparation admission and joining
    /// active synchronous writers ensures the following panic media deletion
    /// is the last filesystem mutation before the transaction can complete.
    func resetForPanic() {
        imagePreparationBarrier.invalidateAndWait()
        activeImagePreparationTokens.removeAll(keepingCapacity: false)
        pendingImageWriteBarrier.invalidateAndWait()
        deletionGeneration &+= 1
        peersResolvingReconnectRetry.removeAll(keepingCapacity: false)
        for task in reconnectRetryExpiryTasks.values {
            task.cancel()
        }
        reconnectRetryExpiryTasks.removeAll(keepingCapacity: false)
        for entry in remoteUploadTasks.values {
            entry.task.cancel()
        }
        remoteUploadTasks.removeAll(keepingCapacity: false)
        reconnectRetryRecords.removeAll(keepingCapacity: false)
        pendingInitialCapabilityReprobes.removeAll(keepingCapacity: false)
        reprobedInitialCapabilityMessageIDs.removeAll(keepingCapacity: false)
        let transferIDs = Set(transferIdToMessageIDs.keys)
        transferIdToMessageIDs.removeAll(keepingCapacity: false)
        messageIDToTransferId.removeAll(keepingCapacity: false)
        for transferID in transferIDs {
            context?.cancelTransfer(transferID)
        }
    }
}
