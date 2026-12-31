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
final class ImagePreparationBarrier: @unchecked Sendable {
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
    let imagePreparationBarrier = ImagePreparationBarrier()
    let pendingImageWriteBarrier = ImagePreparationBarrier()
    private let prepareVoiceNotePacket: @Sendable (URL) throws -> BitchatFilePacket
    let purgeImageCache: @Sendable (URL) -> Void
    let blossomMediaService: BlossomMediaService
    let reconnectRetryLimits: PrivateMediaReconnectRetryLimits
    let now: () -> Date
    let transferIDFactory: (String) -> String

    var transferIdToMessageIDs: [String: [String]] = [:]
    var messageIDToTransferId: [String: String] = [:]
    var deletionGeneration: UInt64 = 0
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
    var remoteUploadTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Holds initial encrypted private-media sends so a MainActor → transport
    /// session-rotation race that rejects with `.awaitingCapabilityProof` can
    /// transparently re-resolve capability proof once instead of failing.
    var pendingInitialCapabilityReprobes: [String: (packet: BitchatFilePacket, peerID: PeerID)] = [:]
    var reprobedInitialCapabilityMessageIDs: Set<String> = []

    /// Messages that still hold capability re-probe state. A send that has
    /// ended must not be counted here.
    var initialCapabilityReprobeStateCount: Int {
        pendingInitialCapabilityReprobes.count + reprobedInitialCapabilityMessageIDs.count
    }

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

    var activeAsyncTransferTaskCount = 0
    var activeImagePreparationTokens: [PeerID: Set<UUID>] = [:]

    func finishAsyncTransferTask() {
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

    func isInactiveGroup(_ peerID: PeerID?) -> Bool {
        guard let peerID, peerID.isGroup else { return false }
        guard let context else { return true }
        return !context.isActiveGroup(peerID)
    }

    func abortInactiveGroupTransfer(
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
}
