//
// ChatMediaTransferCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatMediaTransferCoordinator` against a mock
// `ChatMediaTransferContext` — proving the coordinator works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//
// Real file/codec work remains covered by `ChatMediaPreparationTests`. These
// tests inject paused media preparers to exercise cancellation ownership
// across the detached-preparation/MainActor boundary deterministically.
//

import Testing
import Foundation
import BitFoundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatMediaTransferContext` proving that
/// `ChatMediaTransferCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatMediaTransferContext: ChatMediaTransferContext {
    // Composition state
    var canSendMediaInCurrentContext = true
    var selectedPrivateChatPeer: PeerID?
    var nickname = "me"
    var myPeerID = PeerID(str: "0011223344556677")
    var activeChannel: ChannelID = .mesh
    var nicknamesByPeerID: [PeerID: String] = [:]

    func nicknameForPeer(_ peerID: PeerID) -> String {
        nicknamesByPeerID[peerID] ?? "user"
    }

    // Message state
    var privateChats: [PeerID: [BitchatMessage]] = [:]

    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        var chat = privateChats[peerID] ?? []
        guard !chat.contains(where: { $0.id == message.id }) else { return false }
        chat.append(message)
        privateChats[peerID] = chat
        return true
    }

    private(set) var appendedPublicMessages: [(message: BitchatMessage, conversationID: ConversationID)] = []
    private(set) var removedMessages: [(messageID: String, cleanupFile: Bool)] = []
    private(set) var untombstonedMediaRemovals: [String] = []
    private(set) var outgoingMediaRemovals: [String] = []
    private(set) var systemMessages: [String] = []

    @discardableResult
    func appendPublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) -> Bool {
        appendedPublicMessages.append((message, conversationID))
        return true
    }

    func removeMessage(withID messageID: String, cleanupFile: Bool) {
        removedMessages.append((messageID, cleanupFile))
    }

    func removeUntombstonedMediaMessage(withID messageID: String) {
        untombstonedMediaRemovals.append(messageID)
        removedMessages.append((messageID, false))
    }

    func removeOutgoingMediaMessage(withID messageID: String) {
        outgoingMediaRemovals.append(messageID)
        removedMessages.append((messageID, false))
        for peerID in Array(privateChats.keys) {
            privateChats[peerID]?.removeAll { $0.id == messageID }
            if privateChats[peerID]?.isEmpty == true {
                privateChats.removeValue(forKey: peerID)
            }
        }
    }

    func addSystemMessage(_ content: String) { systemMessages.append(content) }
    private(set) var mediaDeletionRefusals: [String] = []
    func notifyMediaDeletionRefused(messageID: String) {
        mediaDeletionRefusals.append(messageID)
    }

    // Delivery status & dedup
    private(set) var deliveryStatusUpdates: [(messageID: String, status: DeliveryStatus)] = []
    private(set) var recordedContentKeys: [String] = []

    func updateMessageDeliveryStatus(_ messageID: String, status: DeliveryStatus) {
        deliveryStatusUpdates.append((messageID, status))
    }

    func normalizedContentKey(_ content: String) -> String { content.lowercased() }

    func recordContentKey(_ key: String, timestamp: Date) {
        recordedContentKeys.append(key)
    }

    // Mesh file transfer
    private(set) var privateFileSends: [(
        packet: BitchatFilePacket,
        peerID: PeerID,
        transferId: String
    )] = []
    private(set) var privateFileLegacyAllowances: [Bool] = []
    private(set) var privateFileReceiptRetryTransferIDs: [String] = []
    private(set) var broadcastFileSends: [String] = []
    private(set) var cancelledTransfers: [String] = []
    private(set) var privateMediaPolicyResolutionRequests: [PeerID] = []
    private(set) var persistedDeletionBatches: [[String]] = []
    var requiredTombstoneIDs: Set<String> = []
    var deletedMediaPersistenceResult = true
    var deferDeletedMediaPersistence = false
    private var pendingDeletionCompletions: [
        @MainActor (Bool) -> Void
    ] = []
    var privateMediaPolicy: PrivateMediaSendPolicy = .encrypted
    var resolvedPrivateMediaPolicy: PrivateMediaSendPolicy?
    var resolvesPrivateMediaPolicyImmediately = true
    var supportsAuthenticatedPrivateMediaReceipts = false
    var authenticatedPrivateMediaReceiptGeneration = UUID(
        uuidString: "00000000-0000-0000-0000-000000000001"
    )!
    private var pendingPrivateMediaPolicyResolutions: [
        @MainActor (PrivateMediaSendPolicy) -> Void
    ] = []
    private(set) var legacyConsentRequests: [(
        id: UUID,
        peerID: PeerID,
        transferId: String,
        messageID: String
    )] = []
    private(set) var invalidatedLegacyConsents: [(transferId: String, messageID: String)] = []
    private var pendingLegacyConsentIDs: [UUID] = []
    private var legacyConsentCompletions: [UUID: @MainActor (Bool) -> Void] = [:]

    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy {
        privateMediaPolicy
    }

    func authenticatedPrivateMediaReceiptSessionGeneration(
        to peerID: PeerID
    ) -> UUID? {
        supportsAuthenticatedPrivateMediaReceipts
            ? authenticatedPrivateMediaReceiptGeneration
            : nil
    }

    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor (PrivateMediaSendPolicy) -> Void
    ) {
        privateMediaPolicyResolutionRequests.append(peerID)
        if resolvesPrivateMediaPolicyImmediately {
            completion(resolvedPrivateMediaPolicy ?? privateMediaPolicy)
        } else {
            pendingPrivateMediaPolicyResolutions.append(completion)
        }
    }

    var pendingPrivateMediaPolicyResolutionCount: Int {
        pendingPrivateMediaPolicyResolutions.count
    }

    func resolveNextPrivateMediaPolicy(
        _ policy: PrivateMediaSendPolicy? = nil
    ) {
        guard !pendingPrivateMediaPolicyResolutions.isEmpty else { return }
        let completion = pendingPrivateMediaPolicyResolutions.removeFirst()
        completion(
            policy
                ?? resolvedPrivateMediaPolicy
                ?? privateMediaPolicy
        )
    }

    func requestLegacyPrivateMediaConsent(
        for peerID: PeerID,
        transferId: String,
        messageID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let id = UUID()
        legacyConsentRequests.append((id, peerID, transferId, messageID))
        pendingLegacyConsentIDs.append(id)
        legacyConsentCompletions[id] = completion
    }

    func cancelLegacyPrivateMediaConsent(transferId: String, messageID: String) {
        invalidatedLegacyConsents.append((transferId, messageID))
        let matchingIDs = Set(legacyConsentRequests.compactMap { request in
            request.transferId == transferId && request.messageID == messageID
                ? request.id
                : nil
        })
        pendingLegacyConsentIDs.removeAll { matchingIDs.contains($0) }
    }

    func resolveNextLegacyConsent(_ approved: Bool) {
        guard !pendingLegacyConsentIDs.isEmpty else { return }
        let id = pendingLegacyConsentIDs.removeFirst()
        legacyConsentCompletions[id]?(approved)
    }

    func invokeLegacyConsentEvenIfInvalidated(id: UUID, approved: Bool) {
        legacyConsentCompletions[id]?(approved)
    }

    func sendFilePrivate(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool
    ) {
        privateFileSends.append((packet, peerID, transferId))
        privateFileLegacyAllowances.append(allowLegacyFallback)
    }

    func sendFilePrivateReceiptRetry(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    ) {
        privateFileSends.append((packet, peerID, transferId))
        privateFileLegacyAllowances.append(false)
        privateFileReceiptRetryTransferIDs.append(transferId)
    }

    func sendFileBroadcast(_ packet: BitchatFilePacket, transferId: String) {
        broadcastFileSends.append(transferId)
    }

    func cancelTransfer(_ transferId: String) {
        cancelledTransfers.append(transferId)
    }

    func persistDeletedPrivateMedia(
        messageIDs: [String],
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        persistedDeletionBatches.append(messageIDs)
        if deferDeletedMediaPersistence {
            pendingDeletionCompletions.append(completion)
        } else {
            completion(deletedMediaPersistenceResult)
        }
    }

    func requiresPrivateMediaTombstone(messageID: String) -> Bool {
        requiredTombstoneIDs.contains(messageID)
    }

    func resolveNextDeletionPersistence(_ result: Bool? = nil) {
        guard !pendingDeletionCompletions.isEmpty else { return }
        let completion = pendingDeletionCompletions.removeFirst()
        completion(result ?? deletedMediaPersistenceResult)
    }

    var bleMediaReachableOverride: Bool?
    var activeGroupPeerIDs: Set<PeerID> = []
    var nostrIdentityForMedia: NostrIdentity?
    var allowsEncryptedMediaDiskCacheOverride: Bool?
    private(set) var sentRemoteEncryptedMediaMarkers: [(marker: String, peerID: PeerID)] = []

    func isActiveGroup(_ peerID: PeerID) -> Bool {
        activeGroupPeerIDs.contains(peerID)
    }

    func isPeerBLEMediaReachable(_ peerID: PeerID) -> Bool {
        bleMediaReachableOverride ?? !peerID.isGroup
    }

    func currentNostrIdentityForMedia(to peerID: PeerID) -> NostrIdentity? {
        nostrIdentityForMedia
    }

    func sendRemoteEncryptedMediaMarker(_ marker: String, to peerID: PeerID) {
        sentRemoteEncryptedMediaMarkers.append((marker, peerID))
    }

    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool {
        allowsEncryptedMediaDiskCacheOverride ?? PrivacyModeSettings.shouldPersistPrivateHistory()
    }
}

private final class PausedVoiceNotePreparer: @unchecked Sendable {
    private let condition = NSCondition()
    private var started = false
    private var released = false
    private var finished = false

    func prepare(_ url: URL) throws -> BitchatFilePacket {
        condition.lock()
        started = true
        condition.broadcast()
        while !released {
            condition.wait()
        }
        finished = true
        condition.broadcast()
        condition.unlock()
        let content = Data("voice".utf8)
        return BitchatFilePacket(
            fileName: url.lastPathComponent,
            fileSize: UInt64(content.count),
            mimeType: "audio/mp4",
            content: content
        )
    }

    var hasStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return started
    }

    var hasFinished: Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class StaticVoiceNotePreparer: @unchecked Sendable {
    private let packet: BitchatFilePacket

    init(fileName: String, content: Data = Data("voice".utf8)) {
        packet = BitchatFilePacket(
            fileName: fileName,
            fileSize: UInt64(content.count),
            mimeType: "audio/mp4",
            content: content
        )
    }

    func prepare(_ _: URL) throws -> BitchatFilePacket {
        packet
    }
}

private final class DeterministicMediaTransferIDFactory:
    @unchecked Sendable {
    private let lock = NSLock()
    private var nextOrdinal = 0

    func make(messageID: String) -> String {
        lock.lock()
        defer {
            nextOrdinal += 1
            lock.unlock()
        }
        return "\(messageID)-attempt-\(nextOrdinal)"
    }
}

private final class MutableMediaRetryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(interval)
        lock.unlock()
    }
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatMediaTransferCoordinator` against
/// `MockChatMediaTransferContext` with no `ChatViewModel`.
struct ChatMediaTransferCoordinatorContextTests {

    @Test @MainActor
    func enqueueMediaMessage_privateChatAppendsAndRecordsDedupKey() async {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.nicknamesByPeerID[peerID] = "alice"

        let message = coordinator.enqueueMediaMessage(content: "[voice] note.m4a", targetPeer: peerID)

        #expect(context.privateChats[peerID]?.map(\.id) == [message.id])
        #expect(message.isPrivate)
        #expect(message.recipientNickname == "alice")
        #expect(message.senderPeerID == context.myPeerID)
        #expect(message.deliveryStatus == .sending)
        #expect(context.recordedContentKeys == ["[voice] note.m4a"])
        #expect(context.appendedPublicMessages.isEmpty)
    }

    @Test @MainActor
    func enqueueMediaMessage_publicAppendsToActiveConversation() async {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)

        let message = coordinator.enqueueMediaMessage(content: "[image] pic.jpg", targetPeer: nil)

        #expect(context.appendedPublicMessages.map(\.message.id) == [message.id])
        #expect(context.appendedPublicMessages.first?.conversationID == .mesh)
        #expect(!message.isPrivate)
        #expect(message.sender == "me")
        #expect(context.privateChats.isEmpty)
    }

    @Test @MainActor
    func transferEvents_driveDeliveryStatusAndMappingCleanup() async {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        coordinator.registerTransfer(transferId: "t1", messageID: "m1")

        coordinator.handleTransferEvent(.started(id: "t1", totalFragments: 10))
        coordinator.handleTransferEvent(.updated(id: "t1", sentFragments: 4, totalFragments: 10))
        coordinator.handleTransferEvent(.completed(id: "t1", totalFragments: 10))
        // After completion the mapping is gone: further events are ignored.
        coordinator.handleTransferEvent(.updated(id: "t1", sentFragments: 9, totalFragments: 10))

        #expect(context.deliveryStatusUpdates.count == 3)
        #expect(context.deliveryStatusUpdates[0].status == .partiallyDelivered(reached: 0, total: 10))
        #expect(context.deliveryStatusUpdates[1].status == .partiallyDelivered(reached: 4, total: 10))
        #expect(context.deliveryStatusUpdates[2].status == .sent)
        #expect(coordinator.messageIDToTransferId.isEmpty)

        // A cancelled transfer removes the message (with file cleanup).
        coordinator.registerTransfer(transferId: "t2", messageID: "m2")
        coordinator.handleTransferEvent(.cancelled(id: "t2", sentFragments: 1, totalFragments: 5))
        #expect(context.removedMessages.count == 1)
        #expect(context.removedMessages.first?.messageID == "m2")
        #expect(context.removedMessages.first?.cleanupFile == false)
        #expect(context.outgoingMediaRemovals == ["m2"])

        // A pre-start rejection keeps the placeholder visible and failed,
        // including queued post-handshake encryption failures.
        coordinator.registerTransfer(transferId: "t3", messageID: "m3")
        coordinator.handleTransferEvent(.rejected(id: "t3", reason: "encryption failed"))
        #expect(context.deliveryStatusUpdates.last?.messageID == "m3")
        #expect(context.deliveryStatusUpdates.last?.status == .failed(reason: "encryption failed"))
        #expect(coordinator.messageIDToTransferId["m3"] == nil)
    }

    @Test @MainActor
    func cancelMediaSend_cancelsOnlyActiveTransferAndRemovesMessage() async {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        // Two messages share a transfer queue; only the active head cancels
        // the underlying transfer.
        coordinator.registerTransfer(transferId: "t1", messageID: "m1")
        coordinator.registerTransfer(transferId: "t1", messageID: "m2")

        coordinator.cancelMediaSend(messageID: "m2")
        #expect(context.cancelledTransfers.isEmpty)
        #expect(context.removedMessages.map(\.messageID) == ["m2"])

        coordinator.cancelMediaSend(messageID: "m1")
        #expect(context.cancelledTransfers == ["t1"])
        #expect(context.removedMessages.map(\.messageID) == ["m2", "m1"])
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)
    }

    @Test @MainActor
    func resetForPanic_cancelsEveryTransportTransferAndClearsMappings() {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        coordinator.registerTransfer(transferId: "t1", messageID: "m1")
        coordinator.registerTransfer(transferId: "t1", messageID: "m2")
        coordinator.registerTransfer(transferId: "t2", messageID: "m3")

        coordinator.resetForPanic()

        #expect(Set(context.cancelledTransfers) == Set(["t1", "t2"]))
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)
    }

    @Test @MainActor
    func resetForPanic_waitsForActiveImageWriterBeforeReturning() async throws {
        let context = MockChatMediaTransferContext()
        let sourceURL = try makeCoordinatorTestImageURL()
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("panic-prepared-\(UUID().uuidString).jpg")
        let preparer = PausedImagePreparer(outputURL: outputURL)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareImagePacket: { sourceURL in
                try preparer.prepare(sourceURL)
            }
        )
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: outputURL)
        }

        coordinator.sendImage(from: sourceURL)
        #expect(await TestHelpers.waitUntil(
            { preparer.hasStarted },
            timeout: TestConstants.settleTimeout
        ))

        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.02)
            preparer.release()
        }
        coordinator.resetForPanic()

        // The synchronous reset boundary cannot return while a pre-panic
        // writer can still create output. The real panic path deletes media
        // immediately after this method returns.
        #expect(preparer.hasFinished)

        try? FileManager.default.removeItem(at: outputURL)
        #expect(await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: outputURL.path) },
            timeout: TestConstants.settleTimeout
        ))
        await Task.yield()
        #expect(context.privateFileSends.isEmpty)
        #expect(context.broadcastFileSends.isEmpty)
        #expect(context.systemMessages.isEmpty)
    }

    @Test @MainActor
    func imagePreparation_doesNotRetainCoordinatorOrDeallocatedContext() async throws {
        let sourceURL = try makeCoordinatorTestImageURL()
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("released-context-\(UUID().uuidString).jpg")
        let preparer = PausedImagePreparer(outputURL: outputURL)
        var context: MockChatMediaTransferContext? = MockChatMediaTransferContext()
        var coordinator: ChatMediaTransferCoordinator? = ChatMediaTransferCoordinator(
            context: context!,
            prepareImagePacket: { sourceURL in
                try preparer.prepare(sourceURL)
            }
        )
        weak var weakContext: MockChatMediaTransferContext?
        weak var weakCoordinator: ChatMediaTransferCoordinator?
        weakContext = context
        weakCoordinator = coordinator
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: outputURL)
        }

        coordinator?.sendImage(from: sourceURL)
        #expect(await TestHelpers.waitUntil(
            { preparer.hasStarted },
            timeout: TestConstants.longTimeout
        ))

        coordinator = nil
        context = nil
        #expect(weakCoordinator == nil)
        #expect(weakContext == nil)

        preparer.release()
        #expect(await TestHelpers.waitUntil(
            { preparer.hasFinished },
            timeout: TestConstants.longTimeout
        ))
        #expect(await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: outputURL.path) },
            timeout: TestConstants.longTimeout
        ))
    }

    @Test @MainActor
    func deleteMediaMessage_cancelsApprovedTransferBeforeRemovingMapping() {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        coordinator.registerTransfer(transferId: "approved-delete", messageID: "message-delete")

        coordinator.deleteMediaMessage(messageID: "message-delete")

        #expect(context.cancelledTransfers == ["approved-delete"])
        #expect(coordinator.messageIDToTransferId["message-delete"] == nil)
        #expect(context.removedMessages.map(\.messageID) == ["message-delete"])
        #expect(context.removedMessages.first?.cleanupFile == false)
        #expect(
            context.untombstonedMediaRemovals == ["message-delete"]
        )
    }

    @Test @MainActor
    func deleteIncomingStableMediaWaitsForDurableTombstone() {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let messageID = "media-00112233445566778899aabbccddeeff"
        context.requiredTombstoneIDs = [messageID]
        context.deferDeletedMediaPersistence = true
        coordinator.registerTransfer(
            transferId: "incoming-delete",
            messageID: messageID
        )

        coordinator.deleteMediaMessage(messageID: messageID)

        #expect(context.persistedDeletionBatches == [[messageID]])
        #expect(context.removedMessages.isEmpty)
        #expect(context.cancelledTransfers == ["incoming-delete"])
        #expect(coordinator.messageIDToTransferId[messageID] == nil)

        context.resolveNextDeletionPersistence(true)

        #expect(context.cancelledTransfers == ["incoming-delete"])
        #expect(context.removedMessages.map(\.messageID) == [messageID])
        #expect(context.removedMessages.first?.cleanupFile == false)
        #expect(context.untombstonedMediaRemovals.isEmpty)
        #expect(coordinator.messageIDToTransferId[messageID] == nil)
    }

    @Test @MainActor
    func deleteIncomingStableMediaCompletionAfterPanicIsIgnored() {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let messageID = "media-11223344556677889900aabbccddeeff"
        context.requiredTombstoneIDs = [messageID]
        context.deferDeletedMediaPersistence = true

        coordinator.deleteMediaMessage(messageID: messageID)
        #expect(context.persistedDeletionBatches == [[messageID]])

        coordinator.resetForPanic()
        context.resolveNextDeletionPersistence(true)

        #expect(context.removedMessages.isEmpty)
        #expect(context.untombstonedMediaRemovals.isEmpty)
    }

    @Test @MainActor
    func deleteIncomingStableMediaPreservesStateWhenTombstoneFails() {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let messageID = "media-ffeeddccbbaa99887766554433221100"
        context.requiredTombstoneIDs = [messageID]
        context.deletedMediaPersistenceResult = false
        coordinator.registerTransfer(
            transferId: "failed-delete",
            messageID: messageID
        )

        coordinator.deleteMediaMessage(messageID: messageID)

        #expect(context.persistedDeletionBatches == [[messageID]])
        #expect(context.removedMessages.isEmpty)
        #expect(context.cancelledTransfers == ["failed-delete"])
        #expect(coordinator.messageIDToTransferId[messageID] == nil)
        // The refusal must be visible in the affected chat, not just logged.
        #expect(context.mediaDeletionRefusals == [messageID])
    }

    @Test @MainActor
    func deleteStableMediaReleasesRetainedRetryBeforeTombstoneCommit()
        async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        context.deferDeletedMediaPersistence = true
        let fileName = "voice_deadbeefdeadbeef.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let messageID = try #require(
            context.privateChats[peerID]?.first?.id
        )
        let transferID = try #require(
            context.privateFileSends.first?.transferId
        )
        context.requiredTombstoneIDs = [messageID]
        #expect(coordinator.retainedReconnectRetryCount == 1)

        coordinator.deleteMediaMessage(messageID: messageID)

        #expect(context.persistedDeletionBatches == [[messageID]])
        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(coordinator.retainedReconnectRetryBytes == 0)
        #expect(context.cancelledTransfers == [transferID])
        #expect(context.removedMessages.isEmpty)

        coordinator.peerDidReconnect(peerID)
        #expect(context.privateFileSends.count == 1)

        context.resolveNextDeletionPersistence(true)
        #expect(context.removedMessages.map(\.messageID) == [messageID])
    }

    @Test @MainActor
    func legacyCleanupNeverRecursivelyDeletesDirectoryTarget() throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let incoming = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent(
            "files/images/incoming",
            isDirectory: true
        )
        let directoryName = "cleanup-dir-\(UUID().uuidString)"
        let directory = incoming.appendingPathComponent(
            directoryName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let child = directory.appendingPathComponent("child.jpg")
        try Data([0x01]).write(to: child)
        defer { try? FileManager.default.removeItem(at: directory) }
        let message = BitchatMessage(
            id: UUID().uuidString,
            sender: "Peer",
            content:
                "\(MimeType.Category.image.messagePrefix)\(directoryName)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Me"
        )

        coordinator.cleanupLocalFile(forMessage: message)

        #expect(FileManager.default.fileExists(atPath: directory.path))
        #expect(FileManager.default.fileExists(atPath: child.path))
    }

    @Test @MainActor
    func sendVoiceNote_blockedContextRemovesFileAndExplains() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        context.canSendMediaInCurrentContext = false

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-note-test-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02]).write(to: url)

        coordinator.sendVoiceNote(at: url)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(context.systemMessages == ["Voice notes are only available in mesh chats."])
        #expect(context.privateChats.isEmpty)
        #expect(context.appendedPublicMessages.isEmpty)
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
    }

    @Test @MainActor
    func privateVoiceNoteUsesWireDerivableMessageID() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_receipt_\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)

        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let message = try #require(context.privateChats[peerID]?.first)
        let sentPacket = try #require(context.privateFileSends.first?.packet)
        #expect(message.id == PrivateMediaMessageIdentity.stableID(
            for: sentPacket,
            senderPeerID: context.myPeerID,
            recipientPeerID: peerID
        ))
    }

    @Test @MainActor
    func privateImageUsesWireDerivableMessageID() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "99aabbccddeeff00")
        context.selectedPrivateChatPeer = peerID
        let sourceURL = try makeCoordinatorTestImageURL()
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        coordinator.sendImage(from: sourceURL)

        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let message = try #require(context.privateChats[peerID]?.first)
        let sentPacket = try #require(context.privateFileSends.first?.packet)
        #expect(message.id == PrivateMediaMessageIdentity.stableID(
            for: sentPacket,
            senderPeerID: context.myPeerID,
            recipientPeerID: peerID
        ))
        coordinator.cleanupLocalFile(forMessage: message)
    }

    @Test @MainActor
    func panicDuringImagePreparationDeletesStaleOutputWithoutSideEffects() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "99aabbccddeeff00")
        context.selectedPrivateChatPeer = peerID
        let sourceURL = try makeCoordinatorTestImageURL()
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "panic-stale-image-\(UUID().uuidString).jpg"
            )
        let preparer = PausedImagePreparer(outputURL: outputURL)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareImagePacket: { url in try preparer.prepare(url) }
        )
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: outputURL)
        }

        coordinator.sendImage(from: sourceURL)
        #expect(await TestHelpers.waitUntil(
            { preparer.hasStarted },
            timeout: TestConstants.settleTimeout
        ))

        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.02)
            preparer.release()
        }
        coordinator.resetForPanic()

        #expect(await TestHelpers.waitUntil(
            { preparer.hasFinished },
            timeout: TestConstants.settleTimeout
        ))
        #expect(await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: outputURL.path) },
            timeout: TestConstants.settleTimeout
        ))
        #expect(context.privateChats[peerID]?.isEmpty != false)
        #expect(context.appendedPublicMessages.isEmpty)
        #expect(context.privateFileSends.isEmpty)
        #expect(context.broadcastFileSends.isEmpty)
        #expect(context.systemMessages.isEmpty)
        #expect(context.deliveryStatusUpdates.isEmpty)
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)
    }

    @Test @MainActor
    func cancelVoiceNoteDuringDetachedPreparationCannotSendOrRestoreMapping() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "5566778899aabbcc")
        context.selectedPrivateChatPeer = peerID
        let preparer = PausedVoiceNotePreparer()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in try preparer.prepare(url) }
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paused-private-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: url)
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil({ preparer.hasStarted }, timeout: TestConstants.longTimeout))
        let messageID = try #require(context.privateChats[peerID]?.first?.id)
        let transferId = try #require(coordinator.messageIDToTransferId[messageID])

        coordinator.cancelMediaSend(messageID: messageID)
        preparer.release()
        #expect(await TestHelpers.waitUntil({ preparer.hasFinished && context.cancelledTransfers == [transferId] }, timeout: TestConstants.longTimeout))

        #expect(context.cancelledTransfers == [transferId])
        #expect(context.privateFileSends.isEmpty)
        #expect(context.broadcastFileSends.isEmpty)
        #expect(coordinator.messageIDToTransferId[messageID] == nil)
        #expect(coordinator.transferIdToMessageIDs[transferId] == nil)
        #expect(context.removedMessages.map(\.messageID) == [messageID])
    }

    @Test @MainActor
    func deletePublicVoiceNoteDuringDetachedPreparationCannotBroadcastOrRestoreMapping() async throws {
        let context = MockChatMediaTransferContext()
        let preparer = PausedVoiceNotePreparer()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in try preparer.prepare(url) }
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paused-public-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: url)
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil({ preparer.hasStarted }, timeout: TestConstants.longTimeout))
        let messageID = try #require(context.appendedPublicMessages.first?.message.id)
        let transferId = try #require(coordinator.messageIDToTransferId[messageID])

        coordinator.deleteMediaMessage(messageID: messageID)
        preparer.release()
        #expect(await TestHelpers.waitUntil({ preparer.hasFinished && context.cancelledTransfers == [transferId] }, timeout: TestConstants.longTimeout))

        #expect(context.cancelledTransfers == [transferId])
        #expect(context.broadcastFileSends.isEmpty)
        #expect(context.privateFileSends.isEmpty)
        #expect(coordinator.messageIDToTransferId[messageID] == nil)
        #expect(coordinator.transferIdToMessageIDs[transferId] == nil)
        #expect(context.removedMessages.map(\.messageID) == [messageID])
    }

    @Test @MainActor
    func voicePreparationFailureMarksPlaceholderFailedAndClearsEarlyMapping() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "66778899aabbccdd")
        context.selectedPrivateChatPeer = peerID
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { _ in
                throw ChatMediaPreparationError.voiceNoteTooLarge(bytes: 999_999)
            }
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("failing-private-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            {
                context.deliveryStatusUpdates.contains { update in
                    if case .failed = update.status { return true }
                    return false
                }
            },
            timeout: TestConstants.longTimeout
        ))
        let messageID = try #require(context.privateChats[peerID]?.first?.id)

        #expect(coordinator.messageIDToTransferId[messageID] == nil)
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(context.privateFileSends.isEmpty)
        #expect(context.broadcastFileSends.isEmpty)
    }

    @Test @MainActor
    func legacyPrivateVoiceNoteWaitsForPerSendConsent() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .legacyRequiresConsent
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-consent-\(UUID().uuidString).m4a")
        try (Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A voice".utf8)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)

        let prompted = await TestHelpers.waitUntil(
            { context.legacyConsentRequests.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(prompted)
        #expect(context.legacyConsentRequests.map { $0.peerID } == [peerID])
        #expect(context.privateFileSends.isEmpty)

        context.resolveNextLegacyConsent(true)

        #expect(context.privateFileSends.count == 1)
        #expect(context.privateFileLegacyAllowances == [true])
    }

    @Test @MainActor
    func capabilityProofTimeoutTransitionsToConsentWithoutAutomaticRawSend() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "1020304050607080")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .awaitingCapabilityProof
        context.resolvedPrivateMediaPolicy = .legacyRequiresConsent
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proof-timeout-consent-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)

        let prompted = await TestHelpers.waitUntil(
            { context.legacyConsentRequests.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(prompted)
        #expect(context.privateFileSends.isEmpty)
        context.resolveNextLegacyConsent(false)
        #expect(context.privateFileSends.isEmpty)
    }

    @Test @MainActor
    func legacyConsentApprovalAfterCancelCannotSend() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "2233445566778899")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .legacyRequiresConsent
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-cancel-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)
        let prompted = await TestHelpers.waitUntil(
            { context.legacyConsentRequests.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(prompted)
        let request = try #require(context.legacyConsentRequests.first)

        coordinator.cancelMediaSend(messageID: request.messageID)
        #expect(context.invalidatedLegacyConsents.contains {
            $0.transferId == request.transferId && $0.messageID == request.messageID
        })

        // Model a stale framework callback that escaped active invalidation.
        // The coordinator's transfer/message binding check is the final gate.
        context.invokeLegacyConsentEvenIfInvalidated(id: request.id, approved: true)
        #expect(context.privateFileSends.isEmpty)
        #expect(coordinator.messageIDToTransferId[request.messageID] == nil)
    }

    @Test @MainActor
    func legacyConsentApprovalAfterDeleteCannotSend() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "33445566778899aa")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .legacyRequiresConsent
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-delete-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)
        let prompted = await TestHelpers.waitUntil(
            { context.legacyConsentRequests.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(prompted)
        let request = try #require(context.legacyConsentRequests.first)

        coordinator.deleteMediaMessage(messageID: request.messageID)
        context.invokeLegacyConsentEvenIfInvalidated(id: request.id, approved: true)

        #expect(context.invalidatedLegacyConsents.contains {
            $0.transferId == request.transferId && $0.messageID == request.messageID
        })
        #expect(context.privateFileSends.isEmpty)
        #expect(coordinator.messageIDToTransferId[request.messageID] == nil)
    }

    @Test @MainActor
    func pinnedPrivateMediaDowngradeNeverPromptsOrSends() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .blockedDowngrade
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("blocked-downgrade-\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        coordinator.sendVoiceNote(at: url)

        let failed = await TestHelpers.waitUntil(
            { context.deliveryStatusUpdates.contains { update in
                if case .failed = update.status { return true }
                return false
            } },
            timeout: TestConstants.longTimeout
        )
        #expect(failed)
        #expect(context.legacyConsentRequests.isEmpty)
        #expect(context.privateFileSends.isEmpty)
    }

    @Test @MainActor
    func receiptCapableEncryptedMediaRetriesExactPacketAfterReconnect() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        let fileName = "voice_0011223344556677.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let transferIDs = DeterministicMediaTransferIDFactory()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            },
            transferIDFactory: transferIDs.make
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let messageID = try #require(
            context.privateChats[peerID]?.first?.id
        )
        let initial = try #require(
            context.privateFileSends.first
        )
        #expect(PrivateMediaMessageIdentity.isStableID(messageID))
        #expect(coordinator.retainedReconnectRetryCount == 1)

        coordinator.handleTransferEvent(.completed(
            id: initial.transferId,
            totalFragments: 1
        ))
        #expect(coordinator.retainedReconnectRetryCount == 1)
        #expect(context.deliveryStatusUpdates.last?.status == .sent)

        coordinator.peerDidReconnect(peerID)
        #expect(context.privateFileSends.count == 2)
        let retry = try #require(context.privateFileSends.last)
        #expect(retry.packet.encode() == initial.packet.encode())
        #expect(retry.peerID == peerID)
        #expect(retry.transferId != initial.transferId)
        #expect(context.privateFileReceiptRetryTransferIDs == [
            retry.transferId
        ])
        #expect(context.privateFileLegacyAllowances == [false, false])

        coordinator.confirmPrivateMediaDelivery(messageID: messageID)
        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(context.cancelledTransfers == [retry.transferId])
        #expect(context.removedMessages.isEmpty)
        #expect(!context.deliveryStatusUpdates.contains {
            if case .failed = $0.status { return true }
            return false
        })

        // Receipt confirmation removes retry ownership before transport
        // cancellation, so its late callback cannot delete the delivered row
        // or re-arm another reconnect retry.
        coordinator.handleTransferEvent(.cancelled(
            id: retry.transferId,
            sentFragments: 1,
            totalFragments: 2
        ))
        coordinator.peerDidReconnect(peerID)
        #expect(context.privateFileSends.count == 2)
        #expect(context.removedMessages.isEmpty)
        #expect(coordinator.messageIDToTransferId[messageID] == nil)
    }

    @Test @MainActor
    func disconnectClearsDroppedPolicyResolutionSoRetriesRecover() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        let fileName = "voice_3333444455556666.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let initial = try #require(context.privateFileSends.first)
        coordinator.handleTransferEvent(.completed(
            id: initial.transferId,
            totalFragments: 1
        ))
        #expect(coordinator.retainedReconnectRetryCount == 1)

        // The transport accepts this resolution but its completion is never
        // invoked (BLEService queue teardown drops the closure), so the
        // pending entry parks every subsequent reconnect resolution.
        context.resolvesPrivateMediaPolicyImmediately = false
        coordinator.peerDidReconnect(peerID)
        #expect(context.privateMediaPolicyResolutionRequests.count == 1)
        coordinator.peerDidReconnect(peerID)
        #expect(context.privateMediaPolicyResolutionRequests.count == 1)

        // Disconnection invalidates the dropped resolution; the next
        // reconnect must start fresh and complete the retry.
        coordinator.peerDidDisconnect(peerID)
        context.resolvesPrivateMediaPolicyImmediately = true
        coordinator.peerDidReconnect(peerID)
        #expect(context.privateMediaPolicyResolutionRequests.count == 2)
        #expect(context.privateFileSends.count == 2)
        let retry = try #require(context.privateFileSends.last)
        #expect(retry.packet.encode() == initial.packet.encode())
        #expect(retry.peerID == peerID)
        #expect(context.privateFileReceiptRetryTransferIDs == [
            retry.transferId
        ])
    }

    @Test @MainActor
    func bit8OnlyEncryptedMediaNeverRetainsOrAutomaticallyRetries() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .encrypted
        context.supportsAuthenticatedPrivateMediaReceipts = false
        let fileName = "voice_1111222233334444.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let initial = try #require(context.privateFileSends.first)
        coordinator.handleTransferEvent(.completed(
            id: initial.transferId,
            totalFragments: 1
        ))
        coordinator.peerDidReconnect(peerID)
        coordinator.peerDidAuthenticate(peerID)

        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(context.privateFileSends.count == 1)
        #expect(context.privateFileReceiptRetryTransferIDs.isEmpty)
        #expect(context.privateMediaPolicyResolutionRequests.isEmpty)
    }

    @Test @MainActor
    func consentedRawLegacyMediaNeverEntersAutomaticRetry() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.privateMediaPolicy = .legacyRequiresConsent
        // Even a contradictory stale bit-9 observation must not retain an
        // invocation that actually selected the explicit raw path.
        context.supportsAuthenticatedPrivateMediaReceipts = true
        let fileName = "voice_2222333344445555.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.legacyConsentRequests.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        context.resolveNextLegacyConsent(true)
        let initial = try #require(context.privateFileSends.first)
        #expect(context.privateFileLegacyAllowances == [true])
        #expect(coordinator.retainedReconnectRetryCount == 0)

        coordinator.handleTransferEvent(.completed(
            id: initial.transferId,
            totalFragments: 1
        ))
        context.privateMediaPolicy = .encrypted
        coordinator.peerDidReconnect(peerID)
        coordinator.peerDidAuthenticate(peerID)

        #expect(context.privateFileSends.count == 1)
        #expect(context.privateFileReceiptRetryTransferIDs.isEmpty)
        #expect(coordinator.retainedReconnectRetryCount == 0)
    }

    @Test @MainActor
    func authenticatedGenerationSupersedesStaleReconnectResolution() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        context.resolvesPrivateMediaPolicyImmediately = false
        let oldGeneration = context
            .authenticatedPrivateMediaReceiptGeneration
        let newGeneration = UUID(
            uuidString: "00000000-0000-0000-0000-000000000002"
        )!
        let fileName = "voice_3333444455556666.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let transferIDs = DeterministicMediaTransferIDFactory()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            },
            transferIDFactory: transferIDs.make
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let initial = try #require(context.privateFileSends.first)
        coordinator.peerDidReconnect(peerID)
        #expect(context.pendingPrivateMediaPolicyResolutionCount == 1)

        context.authenticatedPrivateMediaReceiptGeneration = newGeneration
        coordinator.peerDidAuthenticate(peerID)
        #expect(context.pendingPrivateMediaPolicyResolutionCount == 2)

        // The old-generation completion lost ownership and is inert.
        context.resolveNextPrivateMediaPolicy(.encrypted)
        #expect(context.privateFileReceiptRetryTransferIDs.isEmpty)
        #expect(context.cancelledTransfers.isEmpty)

        context.resolveNextPrivateMediaPolicy(.encrypted)
        #expect(context.cancelledTransfers == [initial.transferId])
        #expect(context.privateFileReceiptRetryTransferIDs.count == 1)
        #expect(
            context.authenticatedPrivateMediaReceiptGeneration
                == newGeneration
        )
        #expect(oldGeneration != newGeneration)
    }

    @Test @MainActor
    func panicClearsRetainedRetryPendingResolutionAndExpiry() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        context.resolvesPrivateMediaPolicyImmediately = false
        let fileName = "voice_3333444455556666.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            },
            reconnectRetryLimits: PrivateMediaReconnectRetryLimits(
                maxRetainedPackets: 1,
                maxRetainedBytes: 1_024,
                maxRetriesPerMessage: 1,
                retentionSeconds: 0.1,
                maxRetriesPerReconnect: 1
            )
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let initial = try #require(context.privateFileSends.first)
        coordinator.handleTransferEvent(.completed(
            id: initial.transferId,
            totalFragments: 1
        ))
        #expect(coordinator.retainedReconnectRetryCount == 1)

        coordinator.peerDidReconnect(peerID)
        #expect(context.pendingPrivateMediaPolicyResolutionCount == 1)
        let failedBeforePanic = context.deliveryStatusUpdates.filter {
            if case .failed = $0.status { return true }
            return false
        }.count

        coordinator.resetForPanic()
        context.resolveNextPrivateMediaPolicy(.encrypted)
        try await Task.sleep(nanoseconds: 250_000_000)
        coordinator._test_expireReconnectRetries()

        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(coordinator.retainedReconnectRetryBytes == 0)
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)
        #expect(context.privateFileSends.count == 1)
        #expect(context.privateFileReceiptRetryTransferIDs.isEmpty)
        #expect(context.deliveryStatusUpdates.filter {
            if case .failed = $0.status { return true }
            return false
        }.count == failedBeforePanic)
    }

    @Test @MainActor
    func retryCountAndRetentionTimeEndInVisibleFailure() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        let clock = MutableMediaRetryClock(
            Date(timeIntervalSince1970: 4_000)
        )
        let limits = PrivateMediaReconnectRetryLimits(
            maxRetainedPackets: 2,
            maxRetainedBytes: 1_024,
            maxRetriesPerMessage: 1,
            retentionSeconds: 10,
            maxRetriesPerReconnect: 1
        )
        let fileName = "voice_4444555566667777.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let transferIDs = DeterministicMediaTransferIDFactory()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            },
            reconnectRetryLimits: limits,
            now: clock.now,
            transferIDFactory: transferIDs.make
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let initial = try #require(context.privateFileSends.first)
        coordinator.handleTransferEvent(.completed(
            id: initial.transferId,
            totalFragments: 1
        ))
        coordinator.peerDidReconnect(peerID)
        let retryID = try #require(
            context.privateFileReceiptRetryTransferIDs.first
        )
        coordinator.handleTransferEvent(.cancelled(
            id: retryID,
            sentFragments: 0,
            totalFragments: 1
        ))

        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(context.removedMessages.isEmpty)
        #expect(context.deliveryStatusUpdates.contains {
            $0.messageID.hasPrefix("media-")
                && $0.status == .failed(reason: String(
                    localized: "content.delivery.reason.not_delivered",
                    defaultValue: "Not delivered",
                    comment: "Failure reason shown when a private media transfer could not finish"
                ))
        })

        // A separate retained row that locally completed but never received a
        // remote receipt expires to a distinct visible failure.
        let ttlFileName = "voice_5555666677778888.m4a"
        let ttlPreparer = StaticVoiceNotePreparer(
            fileName: ttlFileName
        )
        let ttlCoordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try ttlPreparer.prepare(url)
            },
            reconnectRetryLimits: limits,
            now: clock.now,
            transferIDFactory: transferIDs.make
        )
        let ttlURL = try makeCoordinatorVoiceURL(
            fileName: ttlFileName
        )
        defer {
            try? FileManager.default.removeItem(
                at: ttlURL.deletingLastPathComponent()
            )
        }
        let sendsBeforeTTL = context.privateFileSends.count
        ttlCoordinator.sendVoiceNote(at: ttlURL)
        #expect(await TestHelpers.waitUntil(
            {
                context.privateFileSends.count
                    == sendsBeforeTTL + 1
            },
            timeout: TestConstants.longTimeout
        ))
        let ttlInitial = try #require(context.privateFileSends.last)
        ttlCoordinator.handleTransferEvent(.completed(
            id: ttlInitial.transferId,
            totalFragments: 1
        ))
        clock.advance(by: 10)
        ttlCoordinator._test_expireReconnectRetries()

        #expect(ttlCoordinator.retainedReconnectRetryCount == 0)
        #expect(context.deliveryStatusUpdates.contains {
            $0.status == .failed(
                reason: String(
                    localized:
                        "content.delivery.reason.private_media_delivery_unconfirmed",
                    defaultValue: "Delivery could not be confirmed"
                )
            )
        })
    }

    @Test @MainActor
    func retentionAndPerReconnectWorkAreBounded() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        let limits = PrivateMediaReconnectRetryLimits(
            maxRetainedPackets: 2,
            maxRetainedBytes: 10,
            maxRetriesPerMessage: 2,
            retentionSeconds: 120,
            maxRetriesPerReconnect: 1
        )
        let transferIDs = DeterministicMediaTransferIDFactory()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                let content = Data("voice".utf8)
                return BitchatFilePacket(
                    fileName: url.lastPathComponent,
                    fileSize: UInt64(content.count),
                    mimeType: "audio/mp4",
                    content: content
                )
            },
            reconnectRetryLimits: limits,
            transferIDFactory: transferIDs.make
        )
        let fileNames = [
            "voice_6666777788889999.m4a",
            "voice_777788889999aaaa.m4a",
            "voice_88889999aaaabbbb.m4a"
        ]
        var roots: [URL] = []
        defer {
            for root in roots {
                try? FileManager.default.removeItem(at: root)
            }
        }

        for fileName in fileNames {
            let url = try makeCoordinatorVoiceURL(
                fileName: fileName,
                bytes: Data("voice".utf8)
            )
            roots.append(url.deletingLastPathComponent())
            // The production preparer preserves this stable filename.
            coordinator.sendVoiceNote(at: url)
        }
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 3 },
            timeout: TestConstants.longTimeout
        ))
        #expect(coordinator.retainedReconnectRetryCount == 2)
        #expect(coordinator.retainedReconnectRetryBytes <= 10)

        for send in context.privateFileSends {
            coordinator.handleTransferEvent(.completed(
                id: send.transferId,
                totalFragments: 1
            ))
        }
        coordinator.peerDidReconnect(peerID)
        #expect(context.privateFileReceiptRetryTransferIDs.count == 1)
    }

    @Test @MainActor
    func userCancellationReleasesRetainedBytesAndIgnoresLateEvent() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.supportsAuthenticatedPrivateMediaReceipts = true
        let fileName = "voice_9999aaaabbbbcccc.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: fileName)
        defer {
            try? FileManager.default.removeItem(
                at: url.deletingLastPathComponent()
            )
        }

        coordinator.sendVoiceNote(at: url)
        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        let messageID = try #require(
            context.privateChats[peerID]?.first?.id
        )
        let transferID = try #require(
            context.privateFileSends.first?.transferId
        )

        coordinator.cancelMediaSend(messageID: messageID)
        coordinator.handleTransferEvent(.cancelled(
            id: transferID,
            sentFragments: 0,
            totalFragments: 1
        ))

        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(coordinator.retainedReconnectRetryBytes == 0)
        #expect(context.cancelledTransfers == [transferID])
        #expect(context.removedMessages.map(\.messageID) == [
            messageID
        ])
        #expect(!context.deliveryStatusUpdates.contains {
            if case .failed = $0.status { return true }
            return false
        })
    }

    @Test @MainActor
    func sendVoiceNoteWithCapturedPrivateTargetNeverBroadcastsAfterLeavingDM() async throws {
        let context = MockChatMediaTransferContext()
        let alice = PeerID(str: "a1b2c3d4e5f60708")
        // User left Alice's DM before finalize completed: active selection is now
        // public #mesh (selectedPrivateChatPeer == nil).
        context.selectedPrivateChatPeer = nil
        context.canSendMediaInCurrentContext = true
        context.privateMediaPolicy = .encrypted

        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                BitchatFilePacket(
                    fileName: url.lastPathComponent,
                    fileSize: 5,
                    mimeType: "audio/mp4",
                    content: Data("voice".utf8)
                )
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: "private-note.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        coordinator.sendVoiceNote(at: url, target: .privateChat(alice))

        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        #expect(context.privateFileSends.first?.peerID == alice)
        #expect(context.broadcastFileSends.isEmpty)
        #expect(context.appendedPublicMessages.isEmpty)
    }

    @Test @MainActor
    func sendVoiceNoteWithPublicMeshTargetStaysOnMeshInLocationChannel() async throws {
        let context = MockChatMediaTransferContext()
        // A location channel is active, but the file goes out as a BLE mesh broadcast.
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.canSendMediaInCurrentContext = false

        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                BitchatFilePacket(
                    fileName: url.lastPathComponent,
                    fileSize: 5,
                    mimeType: "audio/mp4",
                    content: Data("voice".utf8)
                )
            }
        )
        let url = try makeCoordinatorVoiceURL(fileName: "mesh-note.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        coordinator.sendVoiceNote(at: url, target: .publicMesh)

        #expect(await TestHelpers.waitUntil(
            { context.broadcastFileSends.count == 1 },
            timeout: TestConstants.longTimeout
        ))
        #expect(context.appendedPublicMessages.count == 1)
        let appended = try #require(context.appendedPublicMessages.first)
        #expect(appended.conversationID == .mesh)
        #expect(appended.message.sender == context.nickname)
        #expect(appended.message.senderPeerID == context.myPeerID)
    }

    @Test @MainActor
    func cleanupLocalFile_andCleanupOutgoingLocalFile_purgeImageDownsamplerCache() throws {
        let context = MockChatMediaTransferContext()
        let cache = ImageDownsampler.DownsampledCache()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            purgeImageCache: { cache.purge(url: $0) }
        )
        let filesRoot = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("files", isDirectory: true)
        let outgoingDir = filesRoot.appendingPathComponent("images/outgoing", isDirectory: true)
        let incomingDir = filesRoot.appendingPathComponent("images/incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: outgoingDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: incomingDir, withIntermediateDirectories: true)

        let imageBytes = TestImageFixtures.makeJPEG(width: 64, height: 64)
        let pinnedDate = Date(timeIntervalSince1970: 1_700_000_000)

        let outgoingName = "cleanup-outgoing-\(UUID().uuidString).jpg"
        let outgoingURL = outgoingDir.appendingPathComponent(outgoingName)
        let incomingName = "cleanup-incoming-\(UUID().uuidString).jpg"
        let incomingURL = incomingDir.appendingPathComponent(incomingName)
        defer {
            try? FileManager.default.removeItem(at: outgoingURL)
            try? FileManager.default.removeItem(at: incomingURL)
            cache.purge(url: outgoingURL)
            cache.purge(url: incomingURL)
        }

        try imageBytes.write(to: outgoingURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: outgoingURL.path)
        try imageBytes.write(to: incomingURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: incomingURL.path)

        _ = try #require(cache.loadDownsampledImage(from: outgoingURL, maxPixelSize: 64))
        _ = try #require(cache.loadDownsampledImage(from: outgoingURL, maxPixelSize: 256))
        _ = try #require(cache.loadDownsampledImage(from: incomingURL, maxPixelSize: 64))

        let outgoingMessage = BitchatMessage(
            id: UUID().uuidString,
            sender: "Me",
            content: "\(MimeType.Category.image.messagePrefix)\(outgoingName)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer"
        )
        coordinator.cleanupOutgoingLocalFile(forMessage: outgoingMessage)
        #expect(!FileManager.default.fileExists(atPath: outgoingURL.path))

        // Rewriting the exact same size and mtime would hit a stale cache entry
        // unless cleanupOutgoingLocalFile explicitly purged ImageDownsampler.
        try imageBytes.write(to: outgoingURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: outgoingURL.path)
        #expect(cache.cachedImage(for: outgoingURL, maxPixelSize: 64) == nil)
        #expect(cache.cachedImage(for: outgoingURL, maxPixelSize: 256) == nil)
        #expect(cache.cachedImage(for: incomingURL, maxPixelSize: 64) != nil)

        let incomingMessage = BitchatMessage(
            id: UUID().uuidString,
            sender: "Peer",
            content: "\(MimeType.Category.image.messagePrefix)\(incomingName)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Me"
        )
        coordinator.cleanupLocalFile(forMessage: incomingMessage)
        #expect(!FileManager.default.fileExists(atPath: incomingURL.path))

        try imageBytes.write(to: incomingURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: incomingURL.path)
        #expect(cache.cachedImage(for: incomingURL, maxPixelSize: 64) == nil)
    }

    @Test @MainActor
    func sendImage_invokesCustomPreparerWithoutDuplicateSourceValidation() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("custom-prepared-\(UUID().uuidString).jpg")
        let dummySourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nonexistent-source-\(UUID().uuidString).png")
        let preparer = PausedImagePreparer(outputURL: outputURL)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareImagePacket: { url in try preparer.prepare(url) }
        )
        let cleanupCalled = LockBox(false)
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: outputURL)
        }

        preparer.release()
        coordinator.sendImage(from: dummySourceURL) {
            cleanupCalled.set(true)
        }

        #expect(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 && cleanupCalled.get() },
            timeout: TestConstants.settleTimeout
        ))
        #expect(context.systemMessages.isEmpty)
    }

    @Test @MainActor
    func panicDuringImagePreparation_purgesPreparedOutputFromImageDownsampler() async throws {
        let context = MockChatMediaTransferContext()
        let peerID = PeerID(str: "99aabbccddeeff00")
        context.selectedPrivateChatPeer = peerID

        let sourceURL = try makeCoordinatorTestImageURL()
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("panic-purge-\(UUID().uuidString).jpg")
        let imageBytes = TestImageFixtures.makeJPEG(width: 64, height: 64)
        let pinnedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let cache = ImageDownsampler.DownsampledCache()

        let preparer = PausedImagePreparer(
            outputURL: outputURL,
            imageBytes: imageBytes
        ) { url in
            try FileManager.default.setAttributes(
                [.modificationDate: pinnedDate],
                ofItemAtPath: url.path
            )
            #expect(cache.loadDownsampledImage(from: url, maxPixelSize: 64) != nil)
        }
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareImagePacket: { url in try preparer.prepare(url) },
            purgeImageCache: { cache.purge(url: $0) }
        )
        defer {
            preparer.release()
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: outputURL)
            cache.purge(url: outputURL)
        }

        coordinator.sendImage(from: sourceURL)
        #expect(await TestHelpers.waitUntil(
            { preparer.hasStarted },
            timeout: TestConstants.settleTimeout
        ))

        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.02)
            preparer.release()
        }
        coordinator.resetForPanic()

        #expect(await TestHelpers.waitUntil(
            { preparer.hasFinished },
            timeout: TestConstants.settleTimeout
        ))
        #expect(await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: outputURL.path) },
            timeout: TestConstants.settleTimeout
        ))

        // Rewriting the exact same bytes and mtime must still miss ImageDownsampler.
        try imageBytes.write(to: outputURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: outputURL.path)
        #expect(cache.cachedImage(for: outputURL, maxPixelSize: 64) == nil)
    }

    @Test @MainActor
    func offlineGroupMediaSendAndTransferProgressEventsUpdateDeliveryStatus() async throws {
        let context = MockChatMediaTransferContext()
        let coordinator = ChatMediaTransferCoordinator(context: context)
        let groupPeer = PeerID(str: "group_" + String(repeating: "a", count: 32))
        context.activeGroupPeerIDs.insert(groupPeer)
        context.selectedPrivateChatPeer = groupPeer

        // 1. Offline group classic voice note (not live-streamed ptt_) fails honestly.
        let classicURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_classic_\(UUID().uuidString).m4a")
        try (Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A voice".utf8)).write(to: classicURL)
        defer { try? FileManager.default.removeItem(at: classicURL) }
        coordinator.sendVoiceNote(at: classicURL)
        #expect(await TestHelpers.waitUntil(
            {
                context.deliveryStatusUpdates.contains {
                    if case .failed = $0.status { return true }
                    return false
                }
            },
            timeout: TestConstants.longTimeout
        ))

        // 2. Offline group live-streamed PTT voice burst (`voice_<16hex>...`) marks `.sent`.
        let liveDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_burst_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: liveDir) }
        let liveURL = liveDir.appendingPathComponent("voice_0123456789abcdef_live.m4a")
        try (Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A live".utf8)).write(to: liveURL)
        coordinator.sendVoiceNote(at: liveURL)
        #expect(await TestHelpers.waitUntil(
            { context.deliveryStatusUpdates.contains { $0.status == .sent } },
            timeout: TestConstants.settleTimeout
        ))

        // 3. handleTransferEvent(.started, .updated, .completed) drives progress -> .sent on a tracked transfer.
        let meshPeer = PeerID(str: "aabbccddeeff0011")
        context.selectedPrivateChatPeer = meshPeer
        let meshURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice_progress_\(UUID().uuidString).m4a")
        try (Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A mesh".utf8)).write(to: meshURL)
        defer { try? FileManager.default.removeItem(at: meshURL) }

        coordinator.sendVoiceNote(at: meshURL)
        #expect(await TestHelpers.waitUntil({ context.privateFileSends.count == 1 }, timeout: TestConstants.longTimeout))
        let transferID = try #require(context.privateFileSends.first?.transferId)
        let messageID = try #require(coordinator.transferIdToMessageIDs[transferID]?.first)

        coordinator.handleTransferEvent(.started(id: transferID, totalFragments: 4))
        coordinator.handleTransferEvent(.updated(id: transferID, sentFragments: 2, totalFragments: 4))
        coordinator.handleTransferEvent(.completed(id: transferID, totalFragments: 4))

        let updates = context.deliveryStatusUpdates.filter { $0.messageID == messageID }.map(\.status)
        #expect(updates.contains(.partiallyDelivered(reached: 0, total: 4)))
        #expect(updates.contains(.partiallyDelivered(reached: 2, total: 4)))
        #expect(updates.contains(.sent))
        #expect(coordinator.transferIdToMessageIDs[transferID] == nil)
    }

    @Test @MainActor
    func unsentVoiceNoteFollowsMeshLossAndReturnDuringRemoteUpload() async throws {
        let peer = PeerID(hexData: Data(repeating: 0x27, count: 32))
        let context = MockChatMediaTransferContext()
        context.selectedPrivateChatPeer = peer
        context.bleMediaReachableOverride = true
        context.privateMediaPolicy = .awaitingCapabilityProof
        context.resolvesPrivateMediaPolicyImmediately = false
        context.nostrIdentityForMedia = try NostrIdentity.generate()

        let blossom = BlossomMediaService(dependencies: BlossomMediaDependencies(
            awaitTorReady: { true },
            isNetworkActivationAllowed: { true },
            performRequest: { _, _ in
                await MainActor.run {
                    context.bleMediaReachableOverride = true
                    context.privateMediaPolicy = .encrypted
                }
                return (Data(), 503)
            },
            now: { Date() }
        ))
        let coordinator = ChatMediaTransferCoordinator(context: context, blossomMediaService: blossom)
        let voiceURL = try makeCoordinatorVoiceURL(fileName: "handoff.m4a")
        defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }
        coordinator.sendVoiceNote(at: voiceURL, target: .privateChat(peer))
        try #require(await TestHelpers.waitUntil(
            { context.pendingPrivateMediaPolicyResolutionCount == 1 }, timeout: TestConstants.settleTimeout
        ))
        context.bleMediaReachableOverride = false
        context.selectedPrivateChatPeer = PeerID(str: "1122334455667788")
        context.resolveNextPrivateMediaPolicy(.awaitingCapabilityProof)

        try #require(await TestHelpers.waitUntil({ !context.privateFileSends.isEmpty }, timeout: TestConstants.settleTimeout))
        #expect(context.privateFileSends.map(\.peerID) == [peer])
        #expect(context.privateFileLegacyAllowances == [false])
        #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
        #expect(context.outgoingMediaRemovals.isEmpty)
    }

    @Test @MainActor
    func sendEncryptedRemoteMedia_uploadsViaInjectedBlossomServiceAndHandlesFailure() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let remotePeer = PeerID(nostr_: senderIdentity.publicKeyHex)
            let suiteName = "blossom-coordinator-di-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let statusBox = LockBox<Int>(200)
            let uploadCount = LockBox<Int>(0)
            let blossom = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        uploadCount.set(uploadCount.get() + 1)
                        let status = statusBox.get()
                        guard (200...299).contains(status) else {
                            return (Data(), status)
                        }
                        let json = "{\"url\":\"https://blossom.primal.net/encrypted-blob-1.bin\"}"
                        return (Data(json.utf8), status)
                    },
                    now: { Date() }
                )
            )

            let context = MockChatMediaTransferContext()
            context.selectedPrivateChatPeer = remotePeer
            context.bleMediaReachableOverride = false
            context.nostrIdentityForMedia = senderIdentity

            let coordinator = ChatMediaTransferCoordinator(
                context: context,
                prepareVoiceNotePacket: { url in
                    let bytes = Data("encrypted-remote-voice-note".utf8)
                    return BitchatFilePacket(
                        fileName: url.lastPathComponent,
                        fileSize: UInt64(bytes.count),
                        mimeType: "audio/mp4",
                        content: bytes
                    )
                },
                blossomMediaService: blossom
            )

            // 1. Success path: uploads via injected Blossom service, removes placeholder, and sends marker.
            let okURL = try makeCoordinatorVoiceURL(fileName: "remote_ok.m4a")
            defer { try? FileManager.default.removeItem(at: okURL.deletingLastPathComponent()) }
            coordinator.sendVoiceNote(at: okURL)

            #expect(await TestHelpers.waitUntil(
                { !context.sentRemoteEncryptedMediaMarkers.isEmpty },
                timeout: TestConstants.settleTimeout
            ))
            #expect(uploadCount.get() == 1)
            let sent = try #require(context.sentRemoteEncryptedMediaMarkers.first)
            #expect(sent.peerID == remotePeer)
            let decoded = try #require(EncryptedRemoteMedia.parseMarker(from: sent.marker))
            #expect(decoded.u == "https://blossom.primal.net/encrypted-blob-1.bin")
            #expect(decoded.m == "audio/mp4")
            #expect(context.outgoingMediaRemovals.count == 1)
            blossom.invalidateEncryptedMediaCache(for: decoded)

            // 2. Failure path: HTTP 500 surfaces `.failed` delivery status on the placeholder.
            statusBox.set(500)
            let failURL = try makeCoordinatorVoiceURL(fileName: "remote_fail.m4a")
            defer { try? FileManager.default.removeItem(at: failURL.deletingLastPathComponent()) }
            coordinator.sendVoiceNote(at: failURL)

            #expect(await TestHelpers.waitUntil(
                {
                    context.deliveryStatusUpdates.contains {
                        if case .failed = $0.status { return true }
                        return false
                    }
                },
                timeout: TestConstants.settleTimeout
            ))
            #expect(uploadCount.get() == 1 + BlossomMediaService.defaultEncryptedBlobServerURLStrings.count)
        }
    }

    private final class SuspendedBlossomUploadHarness: @unchecked Sendable {
        typealias Continuation = CheckedContinuation<(Data, Int), Error>
        private let lock = NSLock()
        private let failOnCancel: Bool
        private var entries: [(id: UUID, continuation: Continuation)] = []
        private var started = 0
        private var cancelled = 0

        init(failOnCancel: Bool = true) {
            self.failOnCancel = failOnCancel
        }

        var startedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return started
        }

        var cancelledCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func performRequest() async throws -> (Data, Int) {
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    started += 1
                    entries.append((id: id, continuation: continuation))
                    lock.unlock()
                }
            } onCancel: {
                self.lock.lock()
                self.cancelled += 1
                if self.failOnCancel,
                   let index = self.entries.firstIndex(where: { $0.id == id }) {
                    let entry = self.entries.remove(at: index)
                    self.lock.unlock()
                    entry.continuation.resume(throwing: CancellationError())
                } else {
                    self.lock.unlock()
                }
            }
        }

        func resumeNext(urlString: String) {
            lock.lock()
            guard !entries.isEmpty else {
                lock.unlock()
                return
            }
            let entry = entries.removeFirst()
            lock.unlock()
            let json = "{\"url\":\"\(urlString)\"}"
            entry.continuation.resume(returning: (Data(json.utf8), 200))
        }

        @MainActor
        func makeService(defaults: UserDefaults) -> BlossomMediaService {
            BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in try await self.performRequest() },
                    now: { Date() }
                )
            )
        }
    }

    @Test @MainActor
    func sendEncryptedRemoteMedia_doesNotRetainSelfOrTrapWhenOwnerDeallocatesMidUpload() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let remotePeer = PeerID(nostr_: senderIdentity.publicKeyHex)
            let suiteName = "blossom-coordinator-dealloc-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let harness = SuspendedBlossomUploadHarness(failOnCancel: false)
            let blossom = harness.makeService(defaults: defaults)
            let voiceURL = try makeCoordinatorVoiceURL(fileName: "remote_dealloc.m4a")
            defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }
            let preparer = StaticVoiceNotePreparer(
                fileName: "remote_dealloc.m4a",
                content: Data("encrypted-remote-voice-dealloc".utf8)
            )

            weak var weakContext: MockChatMediaTransferContext?
            weak var weakCoordinator: ChatMediaTransferCoordinator?

            do {
                let context = MockChatMediaTransferContext()
                context.selectedPrivateChatPeer = remotePeer
                context.bleMediaReachableOverride = false
                context.nostrIdentityForMedia = senderIdentity

                let coordinator = ChatMediaTransferCoordinator(
                    context: context,
                    prepareVoiceNotePacket: { try preparer.prepare($0) },
                    blossomMediaService: blossom
                )
                weakContext = context
                weakCoordinator = coordinator

                coordinator.sendVoiceNote(at: voiceURL)
                #expect(await TestHelpers.waitUntil(
                    { harness.startedCount == 1 },
                    timeout: TestConstants.settleTimeout
                ))
            }

            // Dropping the owner while the upload is awaiting must not keep
            // `ChatMediaTransferCoordinator` alive past its `context`, and
            // `deinit` cancels the in-flight upload task immediately.
            #expect(weakContext == nil)
            #expect(weakCoordinator == nil)
            #expect(await TestHelpers.waitUntil(
                { harness.cancelledCount == 1 },
                timeout: TestConstants.settleTimeout
            ))

            // Resuming the suspended upload after deallocation must drain on
            // the main actor without trapping.
            harness.resumeNext(urlString: "https://blossom.primal.net/encrypted-blob-dealloc.bin")
            await Task { @MainActor in }.value
            await Task { @MainActor in }.value

            #expect(weakContext == nil)
            #expect(weakCoordinator == nil)
        }
    }

    @Test @MainActor
    func sendEncryptedRemoteMedia_cancelsUploadClearsMappingsAndProtectsReplacedSlot() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let remotePeer = PeerID(nostr_: senderIdentity.publicKeyHex)
            let suiteName = "blossom-coordinator-lifecycle-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let harness = SuspendedBlossomUploadHarness()
            let blossom = harness.makeService(defaults: defaults)
            let voiceURL = try makeCoordinatorVoiceURL(fileName: "remote_lifecycle.m4a")
            defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }
            let preparer = StaticVoiceNotePreparer(
                fileName: "remote_lifecycle.m4a",
                content: Data("encrypted-remote-voice-lifecycle".utf8)
            )

            // 1. Completing an upload clears transfer mappings; cancelling mid-upload aborts the task.
            let context = MockChatMediaTransferContext()
            context.selectedPrivateChatPeer = remotePeer
            context.bleMediaReachableOverride = false
            context.nostrIdentityForMedia = senderIdentity

            let coordinator = ChatMediaTransferCoordinator(
                context: context,
                prepareVoiceNotePacket: { try preparer.prepare($0) },
                blossomMediaService: blossom,
                transferIDFactory: { _ in "shared-transfer-slot" }
            )

            coordinator.sendVoiceNote(at: voiceURL)
            try #require(await TestHelpers.waitUntil(
                { harness.startedCount == 1 && coordinator.activeRemoteUploadCount == 1 },
                timeout: TestConstants.settleTimeout
            ))
            let firstPlaceholderID = try #require(context.privateChats[remotePeer]?.first?.id)
            coordinator.cancelMediaSend(messageID: firstPlaceholderID)
            try #require(await TestHelpers.waitUntil(
                { harness.cancelledCount == 1 && coordinator.activeRemoteUploadCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            #expect(coordinator.transferIdToMessageIDs.isEmpty)
            #expect(coordinator.messageIDToTransferId.isEmpty)

            // 2. Replacing an active `remoteUploadTasks[transferId]` slot must not let the
            // cancelled predecessor's `defer` delete the live replacement upload.
            coordinator.sendVoiceNote(at: voiceURL)
            try #require(await TestHelpers.waitUntil(
                { harness.startedCount == 2 && coordinator.activeRemoteUploadCount == 1 },
                timeout: TestConstants.settleTimeout
            ))
            coordinator.sendVoiceNote(at: voiceURL)
            try #require(await TestHelpers.waitUntil(
                { harness.startedCount == 3 && harness.cancelledCount == 2 },
                timeout: TestConstants.settleTimeout
            ))
            await Task { @MainActor in }.value
            #expect(coordinator.activeRemoteUploadCount == 1)

            // Completing the live replacement clears `shared-transfer-slot` mappings cleanly.
            harness.resumeNext(urlString: "https://blossom.primal.net/encrypted-blob-live.bin")
            try #require(await TestHelpers.waitUntil(
                { coordinator.activeRemoteUploadCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            #expect(coordinator.messageIDToTransferId.count == 1) // first unreplaced placeholder only
            coordinator.resetForPanic()
            #expect(coordinator.transferIdToMessageIDs.isEmpty)
            #expect(coordinator.messageIDToTransferId.isEmpty)

            // 3. Retaining `coordinator` past `context` exits cleanly via `weak var context`.
            weak var weakOrphanContext: MockChatMediaTransferContext?
            let orphanCoordinator: ChatMediaTransferCoordinator
            do {
                let orphanContext = MockChatMediaTransferContext()
                orphanContext.selectedPrivateChatPeer = remotePeer
                orphanContext.bleMediaReachableOverride = false
                orphanContext.nostrIdentityForMedia = senderIdentity
                weakOrphanContext = orphanContext

                orphanCoordinator = ChatMediaTransferCoordinator(
                    context: orphanContext,
                    prepareVoiceNotePacket: { try preparer.prepare($0) },
                    blossomMediaService: blossom
                )
                orphanCoordinator.sendVoiceNote(at: voiceURL)
                try #require(await TestHelpers.waitUntil(
                    { harness.startedCount == 4 && orphanCoordinator.activeRemoteUploadCount == 1 },
                    timeout: TestConstants.settleTimeout
                ))
            }
            #expect(weakOrphanContext == nil)
            harness.resumeNext(urlString: "https://blossom.primal.net/encrypted-blob-orphan.bin")
            try #require(await TestHelpers.waitUntil(
                { orphanCoordinator.activeRemoteUploadCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            withExtendedLifetime(orphanCoordinator) {}
        }
    }

    @Test @MainActor
    func sendEncryptedRemoteMedia_ephemeralConversationSkipsDiskPrecache() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-ephemeral-send-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let senderIdentity = try NostrIdentity.generate()
                let remotePeer = PeerID(nostr_: senderIdentity.publicKeyHex)
                let suiteName = "blossom-ephemeral-send-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suiteName))
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suiteName)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                let blossom = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { request, _ in
                            let body = try #require(request.httpBody)
                            let hash = body.sha256Fingerprint()
                            let json = "{\"url\":\"https://nostr.download/\(hash).bin\",\"sha256\":\"\(hash)\"}"
                            return (Data(json.utf8), 200)
                        },
                        now: { Date() }
                    )
                )

                let context = MockChatMediaTransferContext()
                context.selectedPrivateChatPeer = remotePeer
                context.bleMediaReachableOverride = false
                context.nostrIdentityForMedia = senderIdentity
                context.allowsEncryptedMediaDiskCacheOverride = false

                let plaintext = Data("ephemeral-sender-voice-note".utf8)
                let coordinator = ChatMediaTransferCoordinator(
                    context: context,
                    prepareVoiceNotePacket: { url in
                        BitchatFilePacket(
                            fileName: url.lastPathComponent,
                            fileSize: UInt64(plaintext.count),
                            mimeType: "audio/mp4",
                            content: plaintext
                        )
                    },
                    blossomMediaService: blossom
                )

                let voiceURL = try makeCoordinatorVoiceURL(fileName: "remote_ephemeral.m4a")
                defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }
                coordinator.sendVoiceNote(at: voiceURL)

                #expect(await TestHelpers.waitUntil(
                    { !context.sentRemoteEncryptedMediaMarkers.isEmpty },
                    timeout: TestConstants.settleTimeout
                ))
                let sent = try #require(context.sentRemoteEncryptedMediaMarkers.first)
                let descriptor = try #require(EncryptedRemoteMedia.parseMarker(from: sent.marker))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: descriptor) == plaintext)
            }
        }
    }

    @Test @MainActor
    func initialCapabilityProofRejectionReprobesOnceBeforeFailing() async throws {
        let peer = PeerID(str: "aabbccddeeff0011")
        let context = MockChatMediaTransferContext()
        context.selectedPrivateChatPeer = peer
        context.bleMediaReachableOverride = true
        context.privateMediaPolicy = .encrypted
        context.resolvesPrivateMediaPolicyImmediately = false

        let coordinator = ChatMediaTransferCoordinator(context: context)
        let voiceURL = try makeCoordinatorVoiceURL(fileName: "voice_reprobe_race.m4a")
        defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }

        coordinator.sendVoiceNote(at: voiceURL, target: .privateChat(peer))
        try #require(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.settleTimeout
        ))
        let firstSend = try #require(context.privateFileSends.first)
        let messageID = try #require(coordinator.transferIdToMessageIDs[firstSend.transferId]?.first)

        // Simulate a Noise session rotation racing between MainActor's policy
        // check (.encrypted) and BLEService.sendFilePrivate (.awaitingCapabilityProof).
        context.privateMediaPolicy = .awaitingCapabilityProof
        coordinator.handleTransferEvent(
            .rejected(id: firstSend.transferId, reason: coordinator.privateMediaCapabilityUnresolvedReason)
        )

        // Must re-probe once instead of immediately failing the message.
        #expect(context.pendingPrivateMediaPolicyResolutionCount == 1)
        #expect(context.deliveryStatusUpdates.allSatisfy {
            if case .failed = $0.status { return false }
            return true
        })

        // Resolving to .encrypted resends transparently under a fresh transfer ID.
        context.privateMediaPolicy = .encrypted
        context.resolveNextPrivateMediaPolicy(.encrypted)
        try #require(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 2 },
            timeout: TestConstants.settleTimeout
        ))
        let secondSend = try #require(context.privateFileSends.last)
        #expect(secondSend.transferId != firstSend.transferId)
        #expect(secondSend.peerID == peer)
        #expect(context.privateFileLegacyAllowances == [false, false])

        // A second unresolved-capability rejection for the same message must NOT loop; it fails honestly.
        context.privateMediaPolicy = .awaitingCapabilityProof
        coordinator.handleTransferEvent(
            .rejected(id: secondSend.transferId, reason: coordinator.privateMediaCapabilityUnresolvedReason)
        )
        #expect(context.pendingPrivateMediaPolicyResolutionCount == 0)
        #expect(context.deliveryStatusUpdates.contains {
            if $0.messageID == messageID, case .failed(let reason) = $0.status {
                return reason == coordinator.privateMediaCapabilityUnresolvedReason
            }
            return false
        })
        #expect(coordinator.initialCapabilityReprobeStateCount == 0)
    }

    @Test @MainActor
    func reprobeStateIsClearedWhenARetainedSendEndsAsFailed() async throws {
        let peer = PeerID(str: "aabbccddeeff0011")
        let context = MockChatMediaTransferContext()
        context.selectedPrivateChatPeer = peer
        context.bleMediaReachableOverride = true
        context.privateMediaPolicy = .encrypted
        context.supportsAuthenticatedPrivateMediaReceipts = true
        context.resolvesPrivateMediaPolicyImmediately = false
        let fileName = "voice_7777888899990000.m4a"
        let preparer = StaticVoiceNotePreparer(fileName: fileName)
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { url in
                try preparer.prepare(url)
            },
            reconnectRetryLimits: PrivateMediaReconnectRetryLimits(
                maxRetainedPackets: 1,
                maxRetainedBytes: 1_024,
                maxRetriesPerMessage: 1,
                retentionSeconds: 0,
                maxRetriesPerReconnect: 1
            )
        )
        let voiceURL = try makeCoordinatorVoiceURL(fileName: fileName)
        defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }

        coordinator.sendVoiceNote(at: voiceURL, target: .privateChat(peer))
        try #require(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 1 },
            timeout: TestConstants.settleTimeout
        ))
        let firstSend = try #require(context.privateFileSends.first)
        let messageID = try #require(coordinator.transferIdToMessageIDs[firstSend.transferId]?.first)

        // The first unresolved rejection uses the one re-probe.
        context.privateMediaPolicy = .awaitingCapabilityProof
        coordinator.handleTransferEvent(
            .rejected(id: firstSend.transferId, reason: coordinator.privateMediaCapabilityUnresolvedReason)
        )
        #expect(context.pendingPrivateMediaPolicyResolutionCount == 1)
        context.privateMediaPolicy = .encrypted
        context.resolveNextPrivateMediaPolicy(.encrypted)
        try #require(await TestHelpers.waitUntil(
            { context.privateFileSends.count == 2 },
            timeout: TestConstants.settleTimeout
        ))
        let secondSend = try #require(context.privateFileSends.last)
        #expect(coordinator.retainedReconnectRetryCount == 1)

        // The second rejection leaves the message to its retained record.
        // That record then expires and ends the send as failed.
        coordinator.handleTransferEvent(
            .rejected(id: secondSend.transferId, reason: coordinator.privateMediaCapabilityUnresolvedReason)
        )
        coordinator._test_expireReconnectRetries()

        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(context.deliveryStatusUpdates.contains {
            if $0.messageID == messageID, case .failed = $0.status { return true }
            return false
        })
        #expect(coordinator.initialCapabilityReprobeStateCount == 0)
    }

    @Test @MainActor
    func reprobeStateIsClearedWhenAReprobedSendLeavesByRemoteUpload() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let peer = PeerID(hexData: Data(repeating: 0x29, count: 32))
            let suiteName = "blossom-coordinator-reprobe-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let blossom = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        let json = "{\"url\":\"https://blossom.primal.net/encrypted-blob-reprobe.bin\"}"
                        return (Data(json.utf8), 200)
                    },
                    now: { Date() }
                )
            )
            let context = MockChatMediaTransferContext()
            context.selectedPrivateChatPeer = peer
            context.bleMediaReachableOverride = true
            context.privateMediaPolicy = .encrypted
            context.resolvesPrivateMediaPolicyImmediately = false
            context.nostrIdentityForMedia = try NostrIdentity.generate()

            let coordinator = ChatMediaTransferCoordinator(context: context, blossomMediaService: blossom)
            let voiceURL = try makeCoordinatorVoiceURL(fileName: "voice_reprobe_remote.m4a")
            defer { try? FileManager.default.removeItem(at: voiceURL.deletingLastPathComponent()) }

            coordinator.sendVoiceNote(at: voiceURL, target: .privateChat(peer))
            try #require(await TestHelpers.waitUntil(
                { context.privateFileSends.count == 1 },
                timeout: TestConstants.settleTimeout
            ))
            let firstSend = try #require(context.privateFileSends.first)

            // The first unresolved rejection uses the one re-probe.
            context.privateMediaPolicy = .awaitingCapabilityProof
            coordinator.handleTransferEvent(
                .rejected(id: firstSend.transferId, reason: coordinator.privateMediaCapabilityUnresolvedReason)
            )
            #expect(context.pendingPrivateMediaPolicyResolutionCount == 1)

            // The mesh link drops while the proof is pending, so the send
            // leaves by the remote upload and its placeholder is removed.
            context.bleMediaReachableOverride = false
            context.resolveNextPrivateMediaPolicy(.awaitingCapabilityProof)
            try #require(await TestHelpers.waitUntil(
                { !context.sentRemoteEncryptedMediaMarkers.isEmpty },
                timeout: TestConstants.settleTimeout
            ))
            #expect(context.outgoingMediaRemovals.count == 1)
            if let sent = context.sentRemoteEncryptedMediaMarkers.first,
               let decoded = EncryptedRemoteMedia.parseMarker(from: sent.marker) {
                blossom.invalidateEncryptedMediaCache(for: decoded)
            }

            #expect(coordinator.initialCapabilityReprobeStateCount == 0)
        }
    }

    @Test @MainActor
    func sendVoiceNote_leftOrRemovedGroupDoesNotResurrectUploadOrPrecache() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let leftGroupPeer = PeerID(groupID: Data(repeating: 0x5E, count: BitchatGroup.groupIDLength))
            let suiteName = "blossom-left-group-voice-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let uploadCount = LockBox<Int>(0)
            let blossom = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        uploadCount.set(uploadCount.get() + 1)
                        let json = "{\"url\":\"https://blossom.primal.net/left-group-voice.bin\"}"
                        return (Data(json.utf8), 200)
                    },
                    now: { Date() }
                )
            )

            let context = MockChatMediaTransferContext()
            context.nostrIdentityForMedia = senderIdentity

            let voiceBytes = Data("left-group-voice-\(UUID().uuidString)".utf8)
            let probeDescriptor = EncryptedRemoteMediaDescriptor(
                v: EncryptedRemoteMediaDescriptor.currentVersion,
                u: "https://blossom.primal.net/left-group-voice.bin",
                k: Base64URLCoding.encode(Data(repeating: 0x01, count: 32)),
                h: Data(repeating: 0x02, count: 32).hexEncodedString(),
                p: voiceBytes.sha256Fingerprint(),
                m: "audio/mp4",
                n: "left_group_ptt.m4a",
                s: voiceBytes.count
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: probeDescriptor) }

            let coordinator = ChatMediaTransferCoordinator(
                context: context,
                prepareVoiceNotePacket: { url in
                    BitchatFilePacket(
                        fileName: url.lastPathComponent,
                        fileSize: UInt64(voiceBytes.count),
                        mimeType: "audio/mp4",
                        content: voiceBytes
                    )
                },
                blossomMediaService: blossom
            )

            let url = try makeCoordinatorVoiceURL(fileName: "left_group_ptt.m4a", bytes: voiceBytes)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            coordinator.sendVoiceNote(at: url, target: .privateChat(leftGroupPeer))
            _ = await TestHelpers.waitUntil(
                { !FileManager.default.fileExists(atPath: url.path) || !context.sentRemoteEncryptedMediaMarkers.isEmpty },
                timeout: TestConstants.settleTimeout
            )

            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(context.privateChats[leftGroupPeer] == nil)
            #expect(uploadCount.get() == 0)
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: probeDescriptor) == nil)
            #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
            #expect(coordinator.transferIdToMessageIDs.isEmpty)
            #expect(coordinator.messageIDToTransferId.isEmpty)
            #expect(!context.systemMessages.isEmpty)
        }
    }

    @Test @MainActor
    func sendImage_staleLeftGroupSelectionDoesNotResurrectOrUpload() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let leftGroupPeer = PeerID(groupID: Data(repeating: 0x6F, count: BitchatGroup.groupIDLength))
        let suiteName = "blossom-left-group-image-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let uploadCount = LockBox<Int>(0)
        let blossom = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in
                    uploadCount.set(uploadCount.get() + 1)
                    let json = "{\"url\":\"https://blossom.primal.net/left-group-image.bin\"}"
                    return (Data(json.utf8), 200)
                },
                now: { Date() }
            )
        )

        let context = MockChatMediaTransferContext()
        context.canSendMediaInCurrentContext = false
        context.selectedPrivateChatPeer = leftGroupPeer
        context.nostrIdentityForMedia = senderIdentity

        let sourceURL = try makeCoordinatorTestImageURL()
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            blossomMediaService: blossom
        )
        let cleanupCalled = LockBox<Bool>(false)
        coordinator.sendImage(from: sourceURL) {
            cleanupCalled.set(true)
        }

        let expectedNotice = String(
            localized: "system.group.unknown",
            comment: "System message when sending into an unknown group"
        )
        #expect(await TestHelpers.waitUntil({ cleanupCalled.get() }, timeout: TestConstants.settleTimeout))
        _ = await TestHelpers.waitUntil(
            { !context.systemMessages.isEmpty || !context.sentRemoteEncryptedMediaMarkers.isEmpty },
            timeout: TestConstants.settleTimeout
        )

        #expect(context.privateChats[leftGroupPeer] == nil)
        #expect(uploadCount.get() == 0)
        #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)
        #expect(context.systemMessages == [expectedNotice])
    }

    @Test @MainActor
    func sendVoiceNote_activeGroupUploadsToBlossomAndSendsMarker() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let activeGroupPeer = PeerID(groupID: Data(repeating: 0x7A, count: BitchatGroup.groupIDLength))
            let suiteName = "blossom-active-group-voice-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let uploadCount = LockBox<Int>(0)
            let blossom = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        uploadCount.set(uploadCount.get() + 1)
                        let json = "{\"url\":\"https://blossom.primal.net/active-group-voice.bin\"}"
                        return (Data(json.utf8), 200)
                    },
                    now: { Date() }
                )
            )

            let context = MockChatMediaTransferContext()
            context.activeGroupPeerIDs.insert(activeGroupPeer)
            context.nostrIdentityForMedia = senderIdentity

            let voiceBytes = Data("active-group-voice-\(UUID().uuidString)".utf8)
            let coordinator = ChatMediaTransferCoordinator(
                context: context,
                prepareVoiceNotePacket: { url in
                    BitchatFilePacket(
                        fileName: url.lastPathComponent,
                        fileSize: UInt64(voiceBytes.count),
                        mimeType: "audio/mp4",
                        content: voiceBytes
                    )
                },
                blossomMediaService: blossom
            )

            let url = try makeCoordinatorVoiceURL(fileName: "active_group_ptt.m4a", bytes: voiceBytes)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            coordinator.sendVoiceNote(at: url, target: .privateChat(activeGroupPeer))
            #expect(await TestHelpers.waitUntil(
                { !context.sentRemoteEncryptedMediaMarkers.isEmpty },
                timeout: TestConstants.settleTimeout
            ))

            let sent = try #require(context.sentRemoteEncryptedMediaMarkers.first)
            #expect(sent.peerID == activeGroupPeer)
            #expect(uploadCount.get() == 1)
            let descriptor = try #require(EncryptedRemoteMedia.parseMarker(from: sent.marker))
            defer { blossom.invalidateEncryptedMediaCache(for: descriptor) }
            #expect(descriptor.u == "https://blossom.primal.net/active-group-voice.bin")
            #expect(descriptor.m == "audio/mp4")
            #expect(context.outgoingMediaRemovals.count == 1)
        }
    }

    @Test @MainActor
    func sendVoiceNote_groupRemovedDuringDetachedPreparationAbortsWithoutSending() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let groupPeer = PeerID(groupID: Data(repeating: 0x8B, count: BitchatGroup.groupIDLength))
        let suiteName = "blossom-midprep-removed-group-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let uploadCount = LockBox<Int>(0)
        let blossom = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in
                    uploadCount.set(uploadCount.get() + 1)
                    let json = "{\"url\":\"https://blossom.primal.net/midprep-removed.bin\"}"
                    return (Data(json.utf8), 200)
                },
                now: { Date() }
            )
        )

        let context = MockChatMediaTransferContext()
        context.activeGroupPeerIDs.insert(groupPeer)
        context.nostrIdentityForMedia = senderIdentity
        let preparer = PausedVoiceNotePreparer()
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareVoiceNotePacket: { try preparer.prepare($0) },
            blossomMediaService: blossom
        )

        let url = try makeCoordinatorVoiceURL(fileName: "midprep_group_ptt.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        coordinator.sendVoiceNote(at: url, target: .privateChat(groupPeer))
        #expect(await TestHelpers.waitUntil({ preparer.hasStarted }, timeout: TestConstants.settleTimeout))

        // Membership ends before detached audio preparation finishes.
        context.activeGroupPeerIDs.remove(groupPeer)
        preparer.release()

        #expect(await TestHelpers.waitUntil(
            {
                !FileManager.default.fileExists(atPath: url.path)
                    && !context.outgoingMediaRemovals.isEmpty
                    && coordinator.transferIdToMessageIDs.isEmpty
            },
            timeout: TestConstants.settleTimeout
        ))
        #expect(uploadCount.get() == 0)
        #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)
        #expect(!context.systemMessages.isEmpty)
    }

    @Test @MainActor
    func sendVoiceNote_groupRemovedDuringBlossomUploadAbortsWithoutPrecacheOrMarker() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let groupPeer = PeerID(groupID: Data(repeating: 0x9C, count: BitchatGroup.groupIDLength))
            let suiteName = "blossom-midupload-removed-group-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let uploadGate = UploadSuspensionGate()
            let uploadCount = LockBox<Int>(0)
            let blossom = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        uploadCount.set(uploadCount.get() + 1)
                        await uploadGate.waitUntilReleased()
                        let json = "{\"url\":\"https://blossom.primal.net/midupload-removed.bin\"}"
                        return (Data(json.utf8), 200)
                    },
                    now: { Date() }
                )
            )

            let context = MockChatMediaTransferContext()
            context.activeGroupPeerIDs.insert(groupPeer)
            context.nostrIdentityForMedia = senderIdentity

            let voiceBytes = Data("midupload-group-voice-\(UUID().uuidString)".utf8)
            let fileName = "midupload_group_ptt_\(UUID().uuidString).m4a"
            let probeDescriptor = EncryptedRemoteMediaDescriptor(
                v: EncryptedRemoteMediaDescriptor.currentVersion,
                u: "https://blossom.primal.net/midupload-removed.bin",
                k: Base64URLCoding.encode(Data(repeating: 0x03, count: 32)),
                h: Data(repeating: 0x04, count: 32).hexEncodedString(),
                p: voiceBytes.sha256Fingerprint(),
                m: "audio/mp4",
                n: fileName,
                s: voiceBytes.count
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: probeDescriptor) }

            let coordinator = ChatMediaTransferCoordinator(
                context: context,
                prepareVoiceNotePacket: { url in
                    BitchatFilePacket(
                        fileName: url.lastPathComponent,
                        fileSize: UInt64(voiceBytes.count),
                        mimeType: "audio/mp4",
                        content: voiceBytes
                    )
                },
                blossomMediaService: blossom
            )

            let url = try makeCoordinatorOutgoingVoiceURL(fileName: fileName, bytes: voiceBytes)
            defer { try? FileManager.default.removeItem(at: url) }

            coordinator.sendVoiceNote(at: url, target: .privateChat(groupPeer))
            await uploadGate.waitUntilEntered()
            #expect(context.privateChats[groupPeer]?.count == 1)

            // Match `cleanupRemovedGroup` + `cancelOutgoingMediaSends` ordering while the HTTP upload is suspended:
            // unregister transfer ownership, unlink the local outgoing `.m4a`, remove the thread, and drop group state.
            for pendingMessage in context.privateChats[groupPeer] ?? [] {
                coordinator.cancelMediaTransferForConversationClear(messageID: pendingMessage.id)
                coordinator.cleanupOutgoingLocalFile(forMessage: pendingMessage)
            }
            context.privateChats.removeValue(forKey: groupPeer)
            context.activeGroupPeerIDs.remove(groupPeer)
            await uploadGate.release()

            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(context.privateChats[groupPeer] == nil)
            #expect(coordinator.transferIdToMessageIDs.isEmpty)
            #expect(coordinator.messageIDToTransferId.isEmpty)
            #expect(await TestHelpers.waitUntil(
                { uploadCount.get() == 1 && coordinator.activeAsyncTransferTaskCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: probeDescriptor) == nil)
            #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
            #expect(context.privateChats[groupPeer] == nil)
        }
    }

    @Test @MainActor
    func sendVoiceNote_groupRemovedMidBlossomUploadWithoutPreCancelAbortsOnResume() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let senderIdentity = try NostrIdentity.generate()
            let groupPeer = PeerID(groupID: Data(repeating: 0x9D, count: BitchatGroup.groupIDLength))
            let suiteName = "blossom-midupload-direct-abort-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let uploadGate = UploadSuspensionGate()
            let uploadCount = LockBox<Int>(0)
            let blossom = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        uploadCount.set(uploadCount.get() + 1)
                        await uploadGate.waitUntilReleased()
                        let json = "{\"url\":\"https://blossom.primal.net/midupload-direct-abort.bin\"}"
                        return (Data(json.utf8), 200)
                    },
                    now: { Date() }
                )
            )

            let context = MockChatMediaTransferContext()
            context.activeGroupPeerIDs.insert(groupPeer)
            context.nostrIdentityForMedia = senderIdentity

            let voiceBytes = Data("midupload-direct-abort-\(UUID().uuidString)".utf8)
            let probeDescriptor = EncryptedRemoteMediaDescriptor(
                v: EncryptedRemoteMediaDescriptor.currentVersion,
                u: "https://blossom.primal.net/midupload-direct-abort.bin",
                k: Base64URLCoding.encode(Data(repeating: 0x05, count: 32)),
                h: Data(repeating: 0x06, count: 32).hexEncodedString(),
                p: voiceBytes.sha256Fingerprint(),
                m: "audio/mp4",
                n: "midupload_direct_abort.m4a",
                s: voiceBytes.count
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: probeDescriptor) }

            let coordinator = ChatMediaTransferCoordinator(
                context: context,
                prepareVoiceNotePacket: { url in
                    BitchatFilePacket(
                        fileName: url.lastPathComponent,
                        fileSize: UInt64(voiceBytes.count),
                        mimeType: "audio/mp4",
                        content: voiceBytes
                    )
                },
                blossomMediaService: blossom
            )

            let url = try makeCoordinatorVoiceURL(fileName: "midupload_direct_abort.m4a", bytes: voiceBytes)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

            coordinator.sendVoiceNote(at: url, target: .privateChat(groupPeer))
            await uploadGate.waitUntilEntered()

            // Membership ends directly during HTTP upload without prior `cancelMediaTransferForConversationClear`.
            context.activeGroupPeerIDs.remove(groupPeer)
            await uploadGate.release()

            let expectedNotice = String(
                localized: "system.group.unknown",
                comment: "System message when sending into an unknown group"
            )
            #expect(await TestHelpers.waitUntil(
                {
                    !context.outgoingMediaRemovals.isEmpty
                        && context.systemMessages.contains(expectedNotice)
                        && coordinator.transferIdToMessageIDs.isEmpty
                },
                timeout: TestConstants.settleTimeout
            ))
            #expect(uploadCount.get() == 1)
            #expect(context.privateChats[groupPeer] == nil)
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: probeDescriptor) == nil)
            #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
            #expect(coordinator.messageIDToTransferId.isEmpty)
        }
    }

    @Test @MainActor
    func sendImage_groupRemovedDuringPreparationAbortsWithoutQueueingOrSurfacingErrorNotice() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let groupPeer = PeerID(groupID: Data(repeating: 0xAE, count: BitchatGroup.groupIDLength))
        let context = MockChatMediaTransferContext()
        context.nostrIdentityForMedia = senderIdentity

        // 1. Group removed while prepared image finishes: deletes output file, never enqueues, posts system.group.unknown.
        context.activeGroupPeerIDs.insert(groupPeer)
        context.selectedPrivateChatPeer = groupPeer
        let sourceURL = try makeCoordinatorTestImageURL()
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let preparedOutputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prepared-group-race-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: preparedOutputURL) }

        let preparer = PausedImagePreparer(outputURL: preparedOutputURL)
        let purgedURLs = LockBox<[URL]>([])
        let coordinator = ChatMediaTransferCoordinator(
            context: context,
            prepareImagePacket: { try preparer.prepare($0) },
            purgeImageCache: { purgedURLs.set(purgedURLs.get() + [$0]) }
        )

        let cleanupCalled = LockBox<Bool>(false)
        coordinator.sendImage(from: sourceURL) {
            cleanupCalled.set(true)
        }
        #expect(await TestHelpers.waitUntil({ preparer.hasStarted }, timeout: TestConstants.settleTimeout))

        context.activeGroupPeerIDs.remove(groupPeer)
        preparer.release()

        let expectedNotice = String(
            localized: "system.group.unknown",
            comment: "System message when sending into an unknown group"
        )
        #expect(await TestHelpers.waitUntil(
            {
                preparer.hasFinished
                    && cleanupCalled.get()
                    && !FileManager.default.fileExists(atPath: preparedOutputURL.path)
                    && context.systemMessages.contains(expectedNotice)
            },
            timeout: TestConstants.settleTimeout
        ))
        #expect(purgedURLs.get().contains(preparedOutputURL))
        #expect(context.privateChats[groupPeer] == nil)
        #expect(context.sentRemoteEncryptedMediaMarkers.isEmpty)
        #expect(coordinator.transferIdToMessageIDs.isEmpty)
        #expect(coordinator.messageIDToTransferId.isEmpty)

        // 2. Group removed while image preparation throws (size limit or generic failure):
        // must not post image-preparation error notices onto the public timeline.
        let prepErrors: [any Error & Sendable] = [
            ChatMediaPreparationError.imageTooLarge(bytes: 9_999_999),
            CoordinatorImageTestError.encodingFailed
        ]
        for prepError in prepErrors {
            let errContext = MockChatMediaTransferContext()
            errContext.activeGroupPeerIDs.insert(groupPeer)
            errContext.selectedPrivateChatPeer = groupPeer
            let errPreparer = PausedImagePreparer(
                outputURL: preparedOutputURL,
                onOutputWritten: { url in
                    try? FileManager.default.removeItem(at: url)
                    throw prepError
                }
            )
            let errCoordinator = ChatMediaTransferCoordinator(
                context: errContext,
                prepareImagePacket: { try errPreparer.prepare($0) }
            )
            let errCleanup = LockBox<Bool>(false)
            errCoordinator.sendImage(from: sourceURL) {
                errCleanup.set(true)
            }
            #expect(await TestHelpers.waitUntil({ errPreparer.hasStarted }, timeout: TestConstants.settleTimeout))

            errContext.activeGroupPeerIDs.remove(groupPeer)
            errPreparer.release()

            #expect(await TestHelpers.waitUntil(
                { errCleanup.get() && errCoordinator.activeAsyncTransferTaskCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            #expect(errContext.systemMessages.isEmpty)
            #expect(errContext.privateChats[groupPeer] == nil)
        }
    }

    @Test @MainActor
    func sendImage_cancelledPreparationBeforeRejoinDoesNotLeakOrPostDuplicateNotice() async throws {
        let senderIdentity = try NostrIdentity.generate()
        let groupPeer = PeerID(groupID: Data(repeating: 0xAF, count: BitchatGroup.groupIDLength))
        let sourceURL = try makeCoordinatorTestImageURL()
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        // 1. Leave/removal cancels in-flight preparation; re-joining before prep finishes
        // must still drop the pre-removal image silently without leaking it to the rejoined group.
        let rejoinContext = MockChatMediaTransferContext()
        rejoinContext.nostrIdentityForMedia = senderIdentity
        rejoinContext.activeGroupPeerIDs.insert(groupPeer)
        rejoinContext.selectedPrivateChatPeer = groupPeer

        let staleOutputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prepared-stale-rejoin-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: staleOutputURL) }

        let stalePreparer = PausedImagePreparer(outputURL: staleOutputURL)
        let purgedURLs = LockBox<[URL]>([])
        let rejoinCoordinator = ChatMediaTransferCoordinator(
            context: rejoinContext,
            prepareImagePacket: { try stalePreparer.prepare($0) },
            purgeImageCache: { purgedURLs.set(purgedURLs.get() + [$0]) }
        )

        let staleCleanup = LockBox<Bool>(false)
        rejoinCoordinator.sendImage(from: sourceURL) {
            staleCleanup.set(true)
        }
        #expect(await TestHelpers.waitUntil({ stalePreparer.hasStarted }, timeout: TestConstants.settleTimeout))

        // Simulate cleanupRemovedGroup followed by an immediate re-invite (group is active again).
        rejoinCoordinator.cancelPendingImagePreparations(forPeerID: groupPeer)
        rejoinContext.activeGroupPeerIDs.insert(groupPeer)
        stalePreparer.release()

        #expect(await TestHelpers.waitUntil(
            {
                stalePreparer.hasFinished
                    && staleCleanup.get()
                    && rejoinCoordinator.activeAsyncTransferTaskCount == 0
                    && !FileManager.default.fileExists(atPath: staleOutputURL.path)
            },
            timeout: TestConstants.settleTimeout
        ))
        #expect(purgedURLs.get().filter { $0 == staleOutputURL }.count == 2)
        #expect(rejoinContext.privateChats[groupPeer] == nil)
        #expect(rejoinContext.sentRemoteEncryptedMediaMarkers.isEmpty)
        #expect(rejoinContext.systemMessages.isEmpty)
        #expect(rejoinCoordinator.transferIdToMessageIDs.isEmpty)
        #expect(rejoinCoordinator.messageIDToTransferId.isEmpty)

        // 2. Leave/removal without re-invite also cleans up silently without posting a
        // duplicate system.group.unknown notice.
        let leaveContext = MockChatMediaTransferContext()
        leaveContext.nostrIdentityForMedia = senderIdentity
        leaveContext.activeGroupPeerIDs.insert(groupPeer)
        leaveContext.selectedPrivateChatPeer = groupPeer

        let leftOutputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prepared-cancelled-leave-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: leftOutputURL) }

        let leftPreparer = PausedImagePreparer(outputURL: leftOutputURL)
        let leftCoordinator = ChatMediaTransferCoordinator(
            context: leaveContext,
            prepareImagePacket: { try leftPreparer.prepare($0) }
        )

        let leftCleanup = LockBox<Bool>(false)
        leftCoordinator.sendImage(from: sourceURL) {
            leftCleanup.set(true)
        }
        #expect(await TestHelpers.waitUntil({ leftPreparer.hasStarted }, timeout: TestConstants.settleTimeout))

        leftCoordinator.cancelPendingImagePreparations(forPeerID: groupPeer)
        leaveContext.activeGroupPeerIDs.remove(groupPeer)
        leftPreparer.release()

        #expect(await TestHelpers.waitUntil(
            {
                leftPreparer.hasFinished
                    && leftCleanup.get()
                    && leftCoordinator.activeAsyncTransferTaskCount == 0
                    && !FileManager.default.fileExists(atPath: leftOutputURL.path)
            },
            timeout: TestConstants.settleTimeout
        ))
        #expect(leaveContext.systemMessages.isEmpty)
        #expect(leaveContext.privateChats[groupPeer] == nil)

        // 3. Cancelled preparation that throws after re-invite must not surface stale error notices.
        let errContext = MockChatMediaTransferContext()
        errContext.activeGroupPeerIDs.insert(groupPeer)
        errContext.selectedPrivateChatPeer = groupPeer
        let errOutputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prepared-cancelled-err-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: errOutputURL) }

        let errPreparer = PausedImagePreparer(
            outputURL: errOutputURL,
            onOutputWritten: { url in
                try? FileManager.default.removeItem(at: url)
                throw ChatMediaPreparationError.imageTooLarge(bytes: 9_999_999)
            }
        )
        let errCoordinator = ChatMediaTransferCoordinator(
            context: errContext,
            prepareImagePacket: { try errPreparer.prepare($0) }
        )
        let errCleanup = LockBox<Bool>(false)
        errCoordinator.sendImage(from: sourceURL) {
            errCleanup.set(true)
        }
        #expect(await TestHelpers.waitUntil({ errPreparer.hasStarted }, timeout: TestConstants.settleTimeout))

        errCoordinator.cancelPendingImagePreparations(forPeerID: groupPeer)
        errPreparer.release()

        #expect(await TestHelpers.waitUntil(
            { errCleanup.get() && errCoordinator.activeAsyncTransferTaskCount == 0 },
            timeout: TestConstants.settleTimeout
        ))
        #expect(errContext.systemMessages.isEmpty)
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private actor UploadSuspensionGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func waitUntilReleased() async {
        entered = true
        for waiter in enteredWaiters {
            waiter.resume()
        }
        enteredWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        for waiter in releaseWaiters {
            waiter.resume()
        }
        releaseWaiters.removeAll()
    }
}

private func makeCoordinatorVoiceURL(
    fileName: String,
    bytes: Data = Data("voice".utf8)
) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "media-retry-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    let url = directory.appendingPathComponent(fileName)
    try bytes.write(to: url)
    return url
}

private func makeCoordinatorOutgoingVoiceURL(
    fileName: String,
    bytes: Data = Data("voice".utf8)
) throws -> URL {
    let base = try FileManager.default.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    ).appendingPathComponent("files/voicenotes/outgoing", isDirectory: true)
    try FileManager.default.createDirectory(
        at: base,
        withIntermediateDirectories: true
    )
    let url = base.appendingPathComponent(fileName)
    try bytes.write(to: url, options: .atomic)
    return url
}

private final class PausedImagePreparer: @unchecked Sendable {
    private let condition = NSCondition()
    private let outputURL: URL
    private let imageBytes: Data
    private let onOutputWritten: (@Sendable (URL) throws -> Void)?
    private var started = false
    private var released = false
    private var finished = false

    init(
        outputURL: URL,
        imageBytes: Data = Data("prepared image".utf8),
        onOutputWritten: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.outputURL = outputURL
        self.imageBytes = imageBytes
        self.onOutputWritten = onOutputWritten
    }

    var hasStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return started
    }

    var hasFinished: Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    func prepare(_ _: URL) throws -> ChatPreparedImage {
        condition.lock()
        started = true
        condition.broadcast()
        while !released {
            condition.wait()
        }
        condition.unlock()

        try imageBytes.write(to: outputURL, options: .atomic)
        try onOutputWritten?(outputURL)
        let packet = BitchatFilePacket(
            fileName: outputURL.lastPathComponent,
            fileSize: UInt64(imageBytes.count),
            mimeType: "image/jpeg",
            content: imageBytes
        )

        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
        return ChatPreparedImage(outputURL: outputURL, packet: packet)
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private func makeCoordinatorTestImageURL() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("coordinator-image-\(UUID().uuidString).png")
    let data = TestImageFixtures.makePNG(width: 16, height: 16)
    guard !data.isEmpty else {
        throw CoordinatorImageTestError.encodingFailed
    }
    try data.write(to: url, options: .atomic)
    return url
}

private enum CoordinatorImageTestError: Error {
    case encodingFailed
}
