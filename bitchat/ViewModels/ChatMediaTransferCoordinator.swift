import BitFoundation
import BitLogger
import Foundation
#if os(iOS)
import UIKit
#endif

/// Synchronous boundary between detached image writers and panic deletion.
///
/// Invalidation closes admission before waiting for writers that already
/// entered. Those writers never need the main actor while inside the boundary,
/// so a synchronous panic transaction can safely join them and then delete
/// every output before reporting completion.
private final class ImagePreparationBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private var generation: UInt64 = 0
    private var activeOperations = 0

    var currentGeneration: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return generation
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return generation == candidate
    }

    func performIfCurrent<T>(
        generation candidate: UInt64,
        operation: () throws -> T
    ) rethrows -> T? {
        condition.lock()
        guard generation == candidate else {
            condition.unlock()
            return nil
        }
        activeOperations += 1
        condition.unlock()

        defer {
            condition.lock()
            activeOperations -= 1
            if activeOperations == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }
        return try operation()
    }

    func invalidateAndWait() {
        condition.lock()
        generation &+= 1
        while activeOperations > 0 {
            condition.wait()
        }
        condition.unlock()
    }
}

/// Runs synchronous media encoding and file I/O on a dispatch worker.
///
/// These operations can legitimately block. Keeping them off Swift's
/// cooperative executor preserves forward progress when several transfers or
/// test doubles wait at the same time.
private func runBlockingMediaPreparation<T>(
    _ operation: @escaping @Sendable () throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                continuation.resume(returning: try operation())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

@MainActor
final class ChatMediaTransferCoordinator {
    private(set) weak var context: (any ChatMediaTransferContext)?
    private let prepareImagePacket: @Sendable (URL) throws -> ChatPreparedImage
    private let imagePreparationBarrier = ImagePreparationBarrier()
    private let pendingImageWriteBarrier = ImagePreparationBarrier()
    private let prepareVoiceNotePacket: @Sendable (URL) throws -> BitchatFilePacket
    private let purgeImageCache: @Sendable (URL) -> Void
    private let blossomMediaService: BlossomMediaService
    let reconnectRetryLimits: PrivateMediaReconnectRetryLimits
    let now: () -> Date
    let transferIDFactory: (String) -> String

    private(set) var transferIdToMessageIDs: [String: [String]] = [:]
    private(set) var messageIDToTransferId: [String: String] = [:]
    private var deletionGeneration: UInt64 = 0
    var reconnectRetryRecords: [
        String: PrivateMediaReconnectRetryRecord
    ] = [:]
    /// A newly authenticated session supersedes any raw-connect policy
    /// resolution still in flight for that peer.
    var peersResolvingReconnectRetry: [
        PeerID: (
            id: UUID,
            replacingActiveTransfer: Bool,
            candidates: [PrivateMediaReconnectRetryCandidate]
        )
    ] = [:]
    var reconnectRetryExpiryTasks: [String: Task<Void, Never>] = [:]
    private var remoteUploadTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Holds initial encrypted private-media sends so a MainActor → transport
    /// session-rotation race that rejects with `.awaitingCapabilityProof` can
    /// transparently re-resolve capability proof once instead of failing.
    private var pendingInitialCapabilityReprobes: [String: (packet: BitchatFilePacket, peerID: PeerID)] = [:]
    private var reprobedInitialCapabilityMessageIDs: Set<String> = []

    deinit {
        for task in reconnectRetryExpiryTasks.values {
            task.cancel()
        }
        for entry in remoteUploadTasks.values {
            entry.task.cancel()
        }
    }

    var activeRemoteUploadCount: Int {
        remoteUploadTasks.count
    }

    var retainedReconnectRetryCount: Int {
        reconnectRetryRecords.count
    }

    var retainedReconnectRetryBytes: Int {
        reconnectRetryRecords.values.reduce(0) { $0 + $1.retainedBytes }
    }

    private(set) var activeAsyncTransferTaskCount = 0
    private var activeImagePreparationTokens: [PeerID: Set<UUID>] = [:]

    private func finishAsyncTransferTask() {
        activeAsyncTransferTaskCount = max(0, activeAsyncTransferTaskCount - 1)
    }

    private func consumeImagePreparationToken(_ token: UUID?, for peerID: PeerID?) -> Bool {
        guard let peerID, let token else { return true }
        guard var tokens = activeImagePreparationTokens[peerID],
              tokens.remove(token) != nil else {
            return false
        }
        if tokens.isEmpty {
            activeImagePreparationTokens.removeValue(forKey: peerID)
        } else {
            activeImagePreparationTokens[peerID] = tokens
        }
        return true
    }

    private func releaseImagePreparationToken(_ token: UUID?, for peerID: PeerID?) {
        _ = consumeImagePreparationToken(token, for: peerID)
    }

    func cancelPendingImagePreparations(forPeerID peerID: PeerID) {
        activeImagePreparationTokens.removeValue(forKey: peerID)
    }

    init(
        context: any ChatMediaTransferContext,
        prepareImagePacket: @escaping @Sendable (URL) throws -> ChatPreparedImage = {
            try ChatMediaPreparation.prepareImagePacket(from: $0)
        },
        prepareVoiceNotePacket: @escaping @Sendable (URL) throws -> BitchatFilePacket = {
            try ChatMediaPreparation.prepareVoiceNotePacket(at: $0)
        },
        purgeImageCache: @escaping @Sendable (URL) -> Void = {
            ImageDownsampler.purge(url: $0)
        },
        blossomMediaService: BlossomMediaService? = nil,
        reconnectRetryLimits: PrivateMediaReconnectRetryLimits =
            PrivateMediaReconnectRetryLimits(),
        now: @escaping () -> Date = Date.init,
        transferIDFactory: @escaping (String) -> String = {
            "\($0)-\(UUID().uuidString)"
        }
    ) {
        self.context = context
        self.prepareImagePacket = prepareImagePacket
        self.prepareVoiceNotePacket = prepareVoiceNotePacket
        self.purgeImageCache = purgeImageCache
        self.blossomMediaService = blossomMediaService ?? .shared
        self.reconnectRetryLimits = reconnectRetryLimits
        self.now = now
        self.transferIDFactory = transferIDFactory
    }

    private func isInactiveGroup(_ peerID: PeerID?) -> Bool {
        guard let peerID, peerID.isGroup else { return false }
        guard let context else { return true }
        return !context.isActiveGroup(peerID)
    }

    private func abortInactiveGroupTransfer(
        peerID: PeerID?,
        messageID: String? = nil,
        localURL: URL? = nil
    ) {
        if let messageID {
            cancelMediaSend(messageID: messageID)
        }
        if let localURL {
            try? FileManager.default.removeItem(at: localURL)
        }
        let peerLabel = peerID?.id ?? "unknown"
        SecureLogger.info("Blocked outgoing media send to inactive group peer=\(peerLabel)", category: .media)
        // Post to the active public timeline rather than the removed group
        // thread so leaving/removal cannot resurrect a deleted conversation.
        context?.addSystemMessage(
            String(localized: "system.group.unknown", comment: "System message when sending into an unknown group")
        )
    }

    func sendVoiceNote(at url: URL, target: VoiceNoteTarget? = nil) {
        guard let context else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let targetPeer: PeerID?
        switch target {
        case .privateChat(let peerID):
            guard !peerID.isGeoDM, !peerID.isGeoChat else {
                SecureLogger.info("Voice note blocked outside mesh/private context", category: .media)
                try? FileManager.default.removeItem(at: url)
                context.addSystemMessage(String(localized: "Voice notes are only available in mesh chats.", comment: "System message when a voice note is attempted outside mesh chats"))
                return
            }
            targetPeer = peerID
        case .publicMesh:
            targetPeer = nil
        case nil:
            targetPeer = context.selectedPrivateChatPeer
            if !isInactiveGroup(targetPeer) {
                guard context.canSendMediaInCurrentContext else {
                    SecureLogger.info("Voice note blocked outside mesh/private context", category: .media)
                    try? FileManager.default.removeItem(at: url)
                    context.addSystemMessage(String(localized: "Voice notes are only available in mesh chats.", comment: "System message when a voice note is attempted outside mesh chats"))
                    return
                }
            }
        }

        if isInactiveGroup(targetPeer) {
            abortInactiveGroupTransfer(peerID: targetPeer, localURL: url)
            return
        }

        let privateMessageID = targetPeer.flatMap { peerID in
            PrivateMediaMessageIdentity.stableID(
                senderPeerID: context.myPeerID,
                recipientPeerID: peerID,
                fileName: url.lastPathComponent
            )
        }
        let message = enqueueMediaMessage(
            content: "\(MimeType.Category.audio.messagePrefix)\(url.lastPathComponent)",
            targetPeer: targetPeer,
            messageID: privateMessageID
        )
        let messageID = message.id
        let transferId = makeTransferID(messageID: messageID)
        // Own the transfer before detached preparation begins. Cancel/delete
        // must be able to invalidate this exact invocation even while file I/O
        // is still running off the main actor.
        registerTransfer(transferId: transferId, messageID: messageID)
        let prepareVoiceNotePacket = self.prepareVoiceNotePacket
        let barrier = imagePreparationBarrier
        let generation = barrier.currentGeneration

        activeAsyncTransferTaskCount += 1
        Task.detached(priority: .userInitiated) { [weak self, barrier] in
            do {
                let packet = try await runBlockingMediaPreparation {
                    try prepareVoiceNotePacket(url)
                }

                await MainActor.run { [weak self, barrier] in
                    guard let self,
                          let context = self.context,
                          barrier.isCurrent(generation),
                          self.isRegisteredTransfer(transferId, messageID: messageID) else {
                        if let self, self.context != nil, self.isInactiveGroup(targetPeer) {
                            try? FileManager.default.removeItem(at: url)
                        }
                        return
                    }
                    guard !self.isInactiveGroup(targetPeer) else {
                        self.abortInactiveGroupTransfer(
                            peerID: targetPeer,
                            messageID: messageID,
                            localURL: url
                        )
                        return
                    }
                    if let peerID = targetPeer {
                        self.beginPrivateMediaSend(
                            packet,
                            to: peerID,
                            transferId: transferId,
                            messageID: messageID
                        )
                    } else {
                        context.sendFileBroadcast(packet, transferId: transferId)
                    }
                }
            } catch ChatMediaPreparationError.voiceNoteTooLarge(let size) {
                SecureLogger.warning("Voice note exceeds size limit (\(size) bytes)", category: .media)
                try? FileManager.default.removeItem(at: url)
                await MainActor.run { [weak self, barrier] in
                    guard let self,
                          self.context != nil,
                          barrier.isCurrent(generation),
                          self.isRegisteredTransfer(transferId, messageID: messageID) else {
                        return
                    }
                    guard !self.isInactiveGroup(targetPeer) else {
                        self.abortInactiveGroupTransfer(peerID: targetPeer, messageID: messageID)
                        return
                    }
                    self.handleMediaSendFailure(messageID: messageID, reason: String(localized: "content.delivery.reason.voice_too_large", comment: "Failure reason shown when a voice note exceeds the size limit"))
                }
            } catch {
                SecureLogger.error("Voice note send failed: \(error)", category: .media)
                await MainActor.run { [weak self, barrier] in
                    guard let self,
                          self.context != nil,
                          barrier.isCurrent(generation),
                          self.isRegisteredTransfer(transferId, messageID: messageID) else {
                        if let self, self.context != nil, self.isInactiveGroup(targetPeer) {
                            try? FileManager.default.removeItem(at: url)
                        }
                        return
                    }
                    guard !self.isInactiveGroup(targetPeer) else {
                        self.abortInactiveGroupTransfer(
                            peerID: targetPeer,
                            messageID: messageID,
                            localURL: url
                        )
                        return
                    }
                    self.handleMediaSendFailure(messageID: messageID, reason: String(localized: "content.delivery.reason.voice_send_failed", comment: "Failure reason shown when a voice note could not be sent"))
                }
            }
            await MainActor.run { [weak self] in
                self?.finishAsyncTransferTask()
            }
        }
    }

    #if os(iOS)
    func processThenSendImage(_ image: UIImage?, destination: MediaDestination? = nil) {
        guard let image else { return }
        prepareAndSendImage(logContext: "Image processing", destination: destination) {
            let processedURL = try ImageUtils.processImage(image)
            return try ChatMediaPreparation.prepareProcessedImagePacket(at: processedURL)
        }
    }
    #elseif os(macOS)
    func processThenSendImage(from url: URL?, destination: MediaDestination? = nil) {
        guard let url else { return }
        sendImage(from: url, destination: destination)
    }
    #endif

    func sendImage(from sourceURL: URL, destination: MediaDestination? = nil, cleanup: (@Sendable () -> Void)? = nil) {
        let prepareImagePacket = self.prepareImagePacket
        prepareAndSendImage(logContext: "Image send preparation", destination: destination, cleanup: cleanup) {
            try prepareImagePacket(sourceURL)
        }
    }

    private func prepareAndSendImage(
        logContext: String,
        destination: MediaDestination? = nil,
        cleanup: (@Sendable () -> Void)? = nil,
        work: @escaping @Sendable () throws -> ChatPreparedImage
    ) {
        guard let context else {
            cleanup?()
            return
        }
        let targetPeer: PeerID?
        if let destination {
            guard destination.allowsImages else {
                SecureLogger.info("Image send blocked outside mesh/private context", category: .media)
                cleanup?()
                context.addSystemMessage(String(localized: "Images are only available in mesh chats.", comment: "System message when an image send is attempted outside mesh chats"))
                return
            }
            targetPeer = destination.targetPeer
        } else {
            targetPeer = context.selectedPrivateChatPeer
            if !isInactiveGroup(targetPeer) {
                guard context.canSendMediaInCurrentContext else {
                    SecureLogger.info("Image send blocked outside mesh/private context", category: .media)
                    cleanup?()
                    context.addSystemMessage(String(localized: "Images are only available in mesh chats.", comment: "System message when an image send is attempted outside mesh chats"))
                    return
                }
            }
        }
        if isInactiveGroup(targetPeer) {
            abortInactiveGroupTransfer(peerID: targetPeer)
            cleanup?()
            return
        }
        let generation = imagePreparationBarrier.currentGeneration
        let barrier = imagePreparationBarrier
        let imageWriteGeneration = pendingImageWriteBarrier.currentGeneration
        let imageBarrier = pendingImageWriteBarrier
        let purgeImageCache = self.purgeImageCache
        let preparationToken: UUID?
        if let targetPeer {
            let token = UUID()
            activeImagePreparationTokens[targetPeer, default: []].insert(token)
            preparationToken = token
        } else {
            preparationToken = nil
        }
        activeAsyncTransferTaskCount += 1
        Task.detached(priority: .userInitiated) { [weak self, barrier, imageBarrier, purgeImageCache] in
            do {
                let prepared = try await runBlockingMediaPreparation {
                    try barrier.performIfCurrent(generation: generation) {
                        try imageBarrier.performIfCurrent(
                            generation: imageWriteGeneration,
                            operation: work
                        )
                    } ?? nil
                }
                if let prepared {
                    await MainActor.run { [weak self, barrier, imageBarrier, purgeImageCache] in
                        let isCurrentPreparation = self?.consumeImagePreparationToken(
                            preparationToken,
                            for: targetPeer
                        ) ?? false
                        guard let self,
                              self.context != nil,
                              barrier.isCurrent(generation),
                              imageBarrier.isCurrent(imageWriteGeneration),
                              isCurrentPreparation,
                              !self.isInactiveGroup(targetPeer) else {
                            purgeImageCache(prepared.outputURL)
                            try? FileManager.default.removeItem(at: prepared.outputURL)
                            purgeImageCache(prepared.outputURL)
                            if let self,
                               self.context != nil,
                               barrier.isCurrent(generation),
                               imageBarrier.isCurrent(imageWriteGeneration),
                               isCurrentPreparation,
                               self.isInactiveGroup(targetPeer) {
                                self.abortInactiveGroupTransfer(peerID: targetPeer)
                            }
                            return
                        }
                        self.enqueuePreparedImage(prepared, targetPeer: targetPeer)
                    }
                }
            } catch ChatMediaPreparationError.imageTooLarge(let size) {
                SecureLogger.warning("Processed image exceeds size limit (\(size) bytes)", category: .media)
                await MainActor.run { [weak self, barrier, imageBarrier] in
                    let isCurrentPreparation = self?.consumeImagePreparationToken(
                        preparationToken,
                        for: targetPeer
                    ) ?? false
                    guard let self,
                          let context = self.context,
                          barrier.isCurrent(generation),
                          imageBarrier.isCurrent(imageWriteGeneration),
                          isCurrentPreparation,
                          !self.isInactiveGroup(targetPeer) else { return }
                    context.addSystemMessage("Image is too large to send.")
                }
            } catch {
                SecureLogger.error("\(logContext) failed: \(error)", category: .media)
                await MainActor.run { [weak self, barrier, imageBarrier] in
                    let isCurrentPreparation = self?.consumeImagePreparationToken(
                        preparationToken,
                        for: targetPeer
                    ) ?? false
                    guard let self,
                          let context = self.context,
                          barrier.isCurrent(generation),
                          imageBarrier.isCurrent(imageWriteGeneration),
                          isCurrentPreparation,
                          !self.isInactiveGroup(targetPeer) else { return }
                    context.addSystemMessage("Failed to prepare image for sending.")
                }
            }
            cleanup?()
            await MainActor.run { [weak self] in
                self?.releaseImagePreparationToken(preparationToken, for: targetPeer)
                self?.finishAsyncTransferTask()
            }
        }
    }

    private func enqueuePreparedImage(_ prepared: ChatPreparedImage, targetPeer: PeerID?) {
        guard let context else {
            purgeImageCache(prepared.outputURL)
            try? FileManager.default.removeItem(at: prepared.outputURL)
            purgeImageCache(prepared.outputURL)
            return
        }
        let privateMessageID = targetPeer.flatMap { peerID in
            PrivateMediaMessageIdentity.stableID(
                for: prepared.packet,
                senderPeerID: context.myPeerID,
                recipientPeerID: peerID
            )
        }
        let message = enqueueMediaMessage(
            content: "\(MimeType.Category.image.messagePrefix)\(prepared.outputURL.lastPathComponent)",
            targetPeer: targetPeer,
            messageID: privateMessageID
        )
        let messageID = message.id
        let transferId = makeTransferID(messageID: messageID)
        registerTransfer(transferId: transferId, messageID: messageID)
        if let peerID = targetPeer {
            beginPrivateMediaSend(
                prepared.packet,
                to: peerID,
                transferId: transferId,
                messageID: messageID
            )
        } else {
            context.sendFileBroadcast(prepared.packet, transferId: transferId)
        }
    }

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
        }

        let key = context.normalizedContentKey(message.content)
        context.recordContentKey(key, timestamp: timestamp)
        return message
    }

    private func beginPrivateMediaSend(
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

    private func continuePrivateMediaSend(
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
    /// bubbles/files its deletion transaction may remove.
    func cancelMediaTransferForConversationClear(messageID: String) {
        cancelAllMediaSendOwners(messageID: messageID)
    }

    func deleteMediaMessage(messageID: String) {
        // Stop every exact sender owner before the durable receiver commit.
        // Otherwise a retained retry or admitted legacy send could transmit
        // after the bubble and payload have been deleted.
        let wasSending = messageIDToTransferId[messageID] != nil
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
                if wasSending {
                    // The bubble stays, but nothing sends it any more.
                    context.updateMessageDeliveryStatus(
                        messageID,
                        status: .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when a message was not delivered"))
                    )
                }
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

    private func cancelAllMediaSendOwners(messageID: String) {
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
