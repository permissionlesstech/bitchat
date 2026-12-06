import BitFoundation
import BitLogger
import Foundation

#if os(iOS)
import UIKit
#endif

struct LegacyPrivateMediaConsentRequest: Identifiable, Equatable {
    let id: UUID
    let peerID: PeerID
    let peerName: String
    let transferId: String
    let messageID: String
}

struct PendingLegacyPrivateMediaConsent {
    let request: LegacyPrivateMediaConsentRequest
    let completion: @MainActor (Bool) -> Void
}

struct PrivateMediaReconnectRetryLimits: Equatable {
    var maxRetainedPackets = 8
    var maxRetainedBytes = 4 * 1024 * 1024
    var maxRetriesPerMessage = 2
    var retentionSeconds: TimeInterval = 120
    var maxRetriesPerReconnect = 2
}

/// The narrow surface `ChatMediaTransferCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` exemplar: the coordinator depends on the
/// minimal context it actually uses instead of holding an `unowned` back-ref
/// to the whole `ChatViewModel`. This keeps the coordinator independently
/// testable (see `ChatMediaTransferCoordinatorContextTests`) and makes its
/// true dependencies explicit.
@MainActor
protocol ChatMediaTransferContext: ChatIdentityContext, Sendable {
    // MARK: Composition state
    var canSendMediaInCurrentContext: Bool { get }
    var selectedPrivateChatPeer: PeerID? { get }
    func nicknameForPeer(_ peerID: PeerID) -> String

    // MARK: Message state
    /// Appends a private message via the single-writer store intent.
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool
    /// Appends a public message via the single-writer store intent
    /// (immediate: outgoing media placeholders must render without batching).
    @discardableResult
    func appendPublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) -> Bool
    func removeMessage(withID messageID: String, cleanupFile: Bool)
    /// Removes a media bubble with direction-scoped cleanup instead of the
    /// broad compatibility cleanup path.
    func removeUntombstonedMediaMessage(withID messageID: String)
    func removeOutgoingMediaMessage(withID messageID: String)
    func addSystemMessage(_ content: String)
    /// Surfaces a refused explicit media deletion in the affected chat so a
    /// wedged delete never looks like success.
    func notifyMediaDeletionRefused(messageID: String)

    // MARK: Delivery status & dedup
    func updateMessageDeliveryStatus(_ messageID: String, status: DeliveryStatus)
    func normalizedContentKey(_ content: String) -> String
    func recordContentKey(_ key: String, timestamp: Date)

    // MARK: Mesh file transfer
    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy
    func authenticatedPrivateMediaReceiptSessionGeneration(to peerID: PeerID) -> UUID?
    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    )
    func requestLegacyPrivateMediaConsent(
        for peerID: PeerID,
        transferId: String,
        messageID: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    )
    func cancelLegacyPrivateMediaConsent(transferId: String, messageID: String)
    func sendFilePrivate(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool
    )
    func sendFilePrivateReceiptRetry(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    )
    func sendFileBroadcast(_ packet: BitchatFilePacket, transferId: String)
    func cancelTransfer(_ transferId: String)
    /// Receiver-side stable-ID deletion commit. Implementations must invoke
    /// completion only after the entire batch is durably tombstoned.
    func persistDeletedPrivateMedia(
        messageIDs: [String],
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    )
    /// Whether any current private-chat copy of this stable ID came from a
    /// remote peer and therefore requires a receiver tombstone.
    func requiresPrivateMediaTombstone(messageID: String) -> Bool

    // MARK: Encrypted remote media (Blossom over Nostr for remote DMs & groups)
    func isPeerBLEMediaReachable(_ peerID: PeerID) -> Bool
    func currentNostrIdentityForMedia(to peerID: PeerID) -> NostrIdentity?
    func sendRemoteEncryptedMediaMarker(_ marker: String, to peerID: PeerID)
    /// Whether decrypted remote media for `peerID` may be written to disk
    /// (false in Stealth Mode, when local history is disabled, or in
    /// `.ephemeral` `duration == 0` conversations).
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool
}

extension ChatMediaTransferContext {
    func isPeerBLEMediaReachable(_ peerID: PeerID) -> Bool { !peerID.isGroup }
    func currentNostrIdentityForMedia(to peerID: PeerID) -> NostrIdentity? { nil }
    func sendRemoteEncryptedMediaMarker(_ marker: String, to peerID: PeerID) {}
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool {
        PrivacyModeSettings.shouldPersistPrivateHistory()
    }
}

extension ChatViewModel: ChatMediaTransferContext {
    // `canSendMediaInCurrentContext`, `selectedPrivateChatPeer`, `nickname`,
    // `myPeerID`, `activeChannel`, `nicknameForPeer(_:)`,
    // `currentPublicSender()`,
    // `appendPublicMessage(_:to:)`, `removeMessage(withID:cleanupFile:)`,
    // `addSystemMessage(_:)`,
    // `updateMessageDeliveryStatus(_:status:)`, `normalizedContentKey(_:)`,
    // and `recordContentKey(_:timestamp:)` are shared requirements with the
    // other contexts or satisfied by existing `ChatViewModel` members. The
    // members below flatten mesh service accesses.

    /// File transfer rides the mesh only. Without that capability the
    /// policy degrades to the safe floor (blocked), matching the old
    /// inert protocol defaults.
    private var fileTransport: MeshFileTransferring? { meshService as? MeshFileTransferring }

    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy {
        fileTransport?.privateMediaSendPolicy(to: peerID) ?? .blockedDowngrade
    }

    func authenticatedPrivateMediaReceiptSessionGeneration(
        to peerID: PeerID
    ) -> UUID? {
        fileTransport?.authenticatedPrivateMediaReceiptSessionGeneration(
            to: peerID
        )
    }

    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    ) {
        guard let fileTransport else {
            Task { @MainActor in completion(.blockedDowngrade) }
            return
        }
        fileTransport.resolvePrivateMediaSendPolicy(to: peerID, completion: completion)
    }

    func requestLegacyPrivateMediaConsent(
        for peerID: PeerID,
        transferId: String,
        messageID: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        enqueueLegacyPrivateMediaConsent(
            for: peerID,
            transferId: transferId,
            messageID: messageID,
            completion: completion
        )
    }

    func cancelLegacyPrivateMediaConsent(transferId: String, messageID: String) {
        invalidateLegacyPrivateMediaConsent(
            transferId: transferId,
            messageID: messageID
        )
    }

    func sendFilePrivate(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool
    ) {
        fileTransport?.sendFilePrivate(
            packet,
            to: peerID,
            transferId: transferId,
            allowLegacyFallback: allowLegacyFallback
        )
    }

    func sendFilePrivateReceiptRetry(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    ) {
        fileTransport?.sendFilePrivateReceiptRetry(
            packet,
            to: peerID,
            transferId: transferId
        )
    }

    func sendFileBroadcast(_ packet: BitchatFilePacket, transferId: String) {
        fileTransport?.sendFileBroadcast(packet, transferId: transferId)
    }

    func cancelTransfer(_ transferId: String) {
        fileTransport?.cancelTransfer(transferId)
    }

    func isPeerBLEMediaReachable(_ peerID: PeerID) -> Bool {
        guard !peerID.isGroup else { return false }
        // A peer can stay in the mesh reachability cache after its link drops.
        // An indirect path needs an established session to take precedence
        // over an available remote media route.
        return meshService.isPeerConnected(peerID)
            || (meshService.isPeerReachable(peerID) && meshService.canDeliverSecurely(to: peerID))
    }

    func currentNostrIdentityForMedia(to peerID: PeerID) -> NostrIdentity? {
        guard NetworkActivationService.shared.activationAllowed,
              peerID.isGroup || hasDirectNostrRoute(for: peerID) else { return nil }
        return try? idBridge.getCurrentNostrIdentity()
    }

    func sendRemoteEncryptedMediaMarker(_ marker: String, to peerID: PeerID) {
        if peerID.isGroup {
            groupCoordinator.sendGroupMessage(marker, to: peerID)
        } else {
            privateConversationCoordinator.sendPrivateMessage(marker, to: peerID)
        }
    }

    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool {
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults) else {
            return false
        }
        return !privatePrivacyAliases(for: peerID).contains {
            encryptedHistoryStore.requiresMemoryOnlyMedia(for: $0)
        }
    }

    /// Resolves every conversation peer ID alias that shares this peer's
    /// identity (16-hex short ID, 64-hex Noise key, and linked account Nostr DM
    /// ID) while keeping location-bound GeoDMs isolated.
    private func privatePrivacyAliases(for peerID: PeerID) -> [PeerID] {
        guard !encryptedHistoryStore.timers.isEmpty,
              !peerID.isGroup,
              !peerID.isGeoChat,
              !peerID.isBridge else {
            return [peerID]
        }
        if peerID.isGeoDM, geoDMGeohashByPeerID[peerID] != nil {
            return [peerID]
        }

        var aliases: Set<PeerID> = [peerID]
        var resolvedNoiseKey = resolveNoiseKeyForPrivacyAliases(peerID)
        var targetFingerprint = getFingerprint(for: peerID)
            ?? storedFingerprint(for: peerID)
            ?? resolvedNoiseKey?.sha256Fingerprint()

        if resolvedNoiseKey == nil, let fingerprint = targetFingerprint {
            resolvedNoiseKey = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint)?.noiseKey
                ?? nostrPeerRouteStore.route(forFingerprint: fingerprint)?.peerNoisePublicKey
        }
        if targetFingerprint == nil, let noiseKey = resolvedNoiseKey {
            targetFingerprint = noiseKey.sha256Fingerprint()
        }

        if let noiseKey = resolvedNoiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let stablePeerID = PeerID(hexData: noiseKey)
            aliases.insert(stablePeerID)
            aliases.insert(PeerID(publicKey: noiseKey))
            if let mappedShort = peerIdentityStore.shortPeerID(forStablePeerID: stablePeerID) {
                aliases.insert(mappedShort)
            }
        }

        addLinkedNostrAliases(
            for: peerID,
            fingerprint: targetFingerprint,
            into: &aliases
        )

        for candidate in encryptedHistoryStore.timers.keys where !aliases.contains(candidate) {
            guard !candidate.isGroup, !candidate.isGeoChat, !candidate.isBridge else { continue }
            if candidate.isGeoDM, geoDMGeohashByPeerID[candidate] != nil { continue }
            let candidateFP = getFingerprint(for: candidate)
                ?? candidate.noiseKey?.sha256Fingerprint()
                ?? storedFingerprint(for: candidate)
            if let targetFingerprint, let candidateFP {
                if candidateFP == targetFingerprint {
                    aliases.insert(candidate)
                }
            } else if (peerID.isShort && candidate.isNoiseKeyHex && candidate.toShort() == peerID)
                || (candidate.isShort && peerID.isNoiseKeyHex && peerID.toShort() == candidate) {
                aliases.insert(candidate)
            }
        }

        return Array(aliases)
    }

    private func resolveNoiseKeyForPrivacyAliases(_ peerID: PeerID) -> Data? {
        if peerID.isGeoDM {
            guard let mapped = nostrKeyMapping[peerID],
                  let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) else {
                return nil
            }
            if let favKey = FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: nostrHex) {
                return favKey
            }
            return nostrPeerRouteStore.routes.first {
                $0.value.nostrPubkeyHex.lowercased() == nostrHex
            }?.key
        }
        if let direct = peerID.noiseKey
            ?? noisePublicKey(for: peerID)
            ?? cachedStablePeerID(for: peerID)?.noiseKey
            ?? offlineStablePeerID(for: peerID)?.noiseKey {
            return direct
        }
        if peerID.isShort {
            return FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID)?.peerNoisePublicKey
                ?? nostrPeerRouteStore.route(forPeerID: peerID)?.peerNoisePublicKey
        }
        return nil
    }

    private func addLinkedNostrAliases(
        for peerID: PeerID,
        fingerprint: String?,
        into aliases: inout Set<PeerID>
    ) {
        var nostrHexes: Set<String> = []
        if let mapped = nostrKeyMapping[peerID],
           let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
            nostrHexes.insert(hex)
        }
        if let fingerprint {
            if let favNostr = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint)?.relationship.peerNostrPublicKey,
               let hex = FavoritesPersistenceService.nostrPubkeyHex(from: favNostr) {
                nostrHexes.insert(hex)
            }
            if let routeNostr = nostrPeerRouteStore.route(forFingerprint: fingerprint)?.nostrPubkeyHex,
               let hex = FavoritesPersistenceService.nostrPubkeyHex(from: routeNostr) {
                nostrHexes.insert(hex)
            }
        }
        for hex in nostrHexes {
            let accountPeerID = PeerID(nostr_: hex)
            if geoDMGeohashByPeerID[accountPeerID] == nil {
                aliases.insert(accountPeerID)
            }
        }
    }

    func removeUntombstonedMediaMessage(withID messageID: String) {
        let message = conversations.message(withID: messageID)
        if let message, !isIncomingPrivateMessage(message) {
            mediaTransferCoordinator.cleanupOutgoingLocalFile(
                forMessage: message
            )
        }
        removeMessage(withID: messageID, cleanupFile: false)
        if let message {
            cleanupLegacyIncomingMediaPayloads(for: [message])
        }
    }

    /// Explicitly deleted LEGACY (non-stable-ID) incoming media has no
    /// durable ID-to-file ownership, so the actual unlink is delegated to
    /// the transport's gated cleanup: a basename that is pending delivery or
    /// reserved by a receipt/deletion transaction stays on disk for bounded
    /// quota cleanup instead. Must run after the bubbles were removed; a
    /// surviving reference in any conversation keeps the payload.
    func cleanupLegacyIncomingMediaPayloads(for messages: [BitchatMessage]) {
        guard let cleanup =
                meshService as? any PrivateMediaDeletionPersisting else {
            return
        }
        let legacyPaths = Set(messages.compactMap { message -> String? in
            guard !PrivateMediaMessageIdentity.isStableID(message.id),
                  isIncomingPrivateMessage(message) else {
                return nil
            }
            return incomingMediaRelativePath(for: message)
        })
        guard !legacyPaths.isEmpty else { return }
        let survivingPaths = Set(
            conversations.conversationsByID.values.lazy
                .flatMap(\.messages)
                .compactMap { message -> String? in
                    guard self.isIncomingPrivateMessage(message) else {
                        return nil
                    }
                    return self.incomingMediaRelativePath(for: message)
                }
        )
        for relativePath in legacyPaths.subtracting(survivingPaths).sorted() {
            cleanup.removeLegacyPrivateMediaPayload(
                relativePath: relativePath
            )
        }
    }

    func removeOutgoingMediaMessage(withID messageID: String) {
        let message = conversations.message(withID: messageID)
        if let message {
            mediaTransferCoordinator.cleanupOutgoingLocalFile(
                forMessage: message
            )
        }
        removeMessage(withID: messageID, cleanupFile: false)
    }

    func persistDeletedPrivateMedia(
        messageIDs: [String],
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        guard !messageIDs.isEmpty else {
            completion(true)
            return
        }
        guard let persistence =
                meshService as? any PrivateMediaDeletionPersisting else {
            completion(false)
            return
        }
        var payloadRelativePaths: [String: String] = [:]
        for messageID in messageIDs {
            guard let message = conversations.message(withID: messageID),
                  isIncomingPrivateMessage(message),
                  let path = incomingMediaRelativePath(for: message) else {
                continue
            }
            payloadRelativePaths[messageID] = path
        }
        persistence.persistDeletedPrivateMedia(
            messageIDs: messageIDs,
            payloadRelativePaths: payloadRelativePaths,
            completion: completion
        )
    }

    func requiresPrivateMediaTombstone(messageID: String) -> Bool {
        guard PrivateMediaMessageIdentity.isStableID(messageID) else {
            return false
        }
        for convID in conversations.conversationIDs(forMessageID: messageID) {
            guard case .direct = convID,
                  let message = conversations.conversationsByID[convID]?.message(withID: messageID),
                  isIncomingPrivateMessage(message) else {
                continue
            }
            return true
        }
        return false
    }

    func notifyMediaDeletionRefused(messageID: String) {
        let owningPeerID = conversations.directPeerID(forMessageID: messageID)
        notifyPrivateMediaDeletionRefused(peerID: owningPeerID)
    }

    /// A refused deletion/clear previously surfaced only in SecureLogger, so
    /// a wedged /clear looked like success. Tell the affected chat that its
    /// bubbles and payloads were intentionally kept.
    func notifyPrivateMediaDeletionRefused(peerID: PeerID?) {
        let copy = String(
            localized: "content.system.media_delete_refused",
            comment: "System message when an explicit media delete or /clear was refused and bubbles/files were kept"
        )
        if let peerID = peerID ?? selectedPrivateChatPeer {
            addLocalPrivateSystemMessage(copy, to: peerID)
        } else {
            addSystemMessage(copy)
        }
    }

    private func isIncomingPrivateMessage(
        _ message: BitchatMessage
    ) -> Bool {
        if let senderPeerID = message.senderPeerID {
            return senderPeerID.toShort() != meshService.myPeerID.toShort()
        }
        return message.sender != nickname
            && !message.sender.hasPrefix(nickname + "#")
    }

    private func incomingMediaRelativePath(
        for message: BitchatMessage
    ) -> String? {
        let categories: [MimeType.Category] = [.audio, .image, .file]
        guard let category = categories.first(where: {
            message.content.hasPrefix($0.messagePrefix)
        }),
        let rawFilename = String(
            message.content.dropFirst(category.messagePrefix.count)
        ).trimmedOrNilIfEmpty,
        let safeFilename =
            (rawFilename as NSString).lastPathComponent.nilIfEmpty,
        safeFilename != ".",
        safeFilename != ".." else {
            return nil
        }
        return "\(category.mediaDir)/incoming/\(safeFilename)"
    }
}
