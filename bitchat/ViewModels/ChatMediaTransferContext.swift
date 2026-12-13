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
/// Follows the `ChatDeliveryContext` / `GeoChannelContext` exemplar: the
/// coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// the owner retains the coordinator and async media/upload callbacks can never
/// trap on owner teardown (see `ChatMediaTransferCoordinatorContextTests`).
@MainActor
protocol ChatMediaTransferContext: ChatIdentityContext {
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
        // Fails closed while history load is in flight or unavailable, and
        // short-circuits immediately when `peerID` itself is `.ephemeral`.
        if encryptedHistoryStore.requiresMemoryOnlyMedia(for: peerID) {
            return false
        }
        guard !peerID.isGroup,
              !peerID.isGeoChat,
              !peerID.isBridge else {
            return true
        }
        if peerID.isGeoDM, geoDMGeohashByPeerID[peerID] != nil {
            return true
        }
        let ephemeralCandidates = encryptedHistoryStore.timers.compactMap { candidate, timer -> PeerID? in
            guard timer == .ephemeral,
                  candidate != peerID,
                  !candidate.isGroup,
                  !candidate.isGeoChat,
                  !candidate.isBridge else {
                return nil
            }
            if candidate.isGeoDM, geoDMGeohashByPeerID[candidate] != nil {
                return nil
            }
            return candidate
        }
        guard !ephemeralCandidates.isEmpty else {
            return true
        }
        // Fail closed while alias-bearing stores are still loading or incomplete so
        // an ephemeral timer on a linked alias cannot be missed on cold launch.
        guard groupStore.isInitialLoadSettled,
              groupStore.hasCompleteRosterState,
              nostrPeerRouteStore.isInitialLoadSettled else {
            return false
        }
        return !privatePrivacyAliases(
            for: peerID,
            ephemeralCandidates: ephemeralCandidates
        ).contains {
            encryptedHistoryStore.requiresMemoryOnlyMedia(for: $0)
        }
    }

    /// Resolves per-conversation `DisappearingTimer.ephemeral` ("RAM only")
    /// direct chats to their linked 64-hex Nostr pubkeys and Noise fingerprint
    /// / peer-ID aliases for `PushNotificationExtensionBridge`, while keeping
    /// location GeoDMs isolated. Returns `nil` while timer or alias stores are
    /// still loading or unavailable so cold-launch syncs never clobber
    /// previously sealed `ephemeralPubkeys`.
    func ephemeralPushFilterForBridge() -> PushWakeupService.EphemeralPushFilter? {
        guard !isInitialPrivateHistoryRestorePending,
              !encryptedHistoryStore.isLoadInFlight,
              !encryptedHistoryStore.isLoadUnavailable else {
            return nil
        }
        let ephemeralCandidates = encryptedHistoryStore.timers.compactMap { candidate, timer -> PeerID? in
            guard timer == .ephemeral,
                  !candidate.isGroup,
                  !candidate.isGeoChat,
                  !candidate.isBridge else {
                return nil
            }
            if candidate.isGeoDM, geoDMGeohashByPeerID[candidate] != nil {
                return nil
            }
            return candidate
        }
        guard !ephemeralCandidates.isEmpty else {
            return PushWakeupService.EphemeralPushFilter()
        }
        guard groupStore.isInitialLoadSettled,
              groupStore.hasCompleteRosterState,
              nostrPeerRouteStore.isInitialLoadSettled else {
            return nil
        }

        var nostrPubkeys: Set<String> = []
        var peerKeys: Set<String> = []
        var unresolvedAccountNostrPeerIDs: Set<String> = []
        for candidate in ephemeralCandidates {
            var candidateNostrPubkeys: Set<String> = []
            let aliases = privatePrivacyAliases(for: candidate, ephemeralCandidates: ephemeralCandidates)
            for alias in aliases {
                guard !(alias.isGeoDM && geoDMGeohashByPeerID[alias] != nil) else { continue }
                peerKeys.insert(alias.id)
                if let fp = getFingerprint(for: alias) ?? storedFingerprint(for: alias) ?? alias.noiseKey?.sha256Fingerprint() {
                    peerKeys.insert(fp)
                }
                if let mapped = nostrKeyMapping[alias],
                   let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
                    candidateNostrPubkeys.insert(hex)
                }
            }
            let resolvedNoiseKey = resolveNoiseKeyForPrivacyAliases(
                candidate,
                ephemeralCandidates: ephemeralCandidates,
                allowGroupLookup: true
            )
            let fingerprint = getFingerprint(for: candidate)
                ?? storedFingerprint(for: candidate)
                ?? resolvedNoiseKey?.sha256Fingerprint()
            var aliasSet = Set(aliases)
            candidateNostrPubkeys.formUnion(
                addLinkedNostrAliases(
                    resolvedNoiseKey: resolvedNoiseKey,
                    fingerprint: fingerprint,
                    into: &aliasSet
                )
            )
            if let resolvedNoiseKey,
               resolvedNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                peerKeys.insert(resolvedNoiseKey.sha256Fingerprint())
                peerKeys.insert(PeerID(hexData: resolvedNoiseKey).id)
                peerKeys.insert(PeerID(publicKey: resolvedNoiseKey).id)
            }
            if candidate.isGeoDM,
               geoDMGeohashByPeerID[candidate] == nil,
               nostrKeyMapping[candidate] == nil {
                for (mappedPeer, mapped) in nostrKeyMapping {
                    guard !(mappedPeer.isGeoDM && geoDMGeohashByPeerID[mappedPeer] != nil) else { continue }
                    if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
                       PeerID(nostr_: hex) == candidate {
                        candidateNostrPubkeys.insert(hex)
                    }
                }
            }
            nostrPubkeys.formUnion(candidateNostrPubkeys)
            if candidate.isGeoDM,
               geoDMGeohashByPeerID[candidate] == nil,
               candidateNostrPubkeys.isEmpty,
               resolvedNoiseKey == nil,
               candidate.bare.count == 16,
               candidate.bare.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) {
                unresolvedAccountNostrPeerIDs.insert(candidate.id)
            }
        }
        return PushWakeupService.EphemeralPushFilter(
            nostrPubkeys: nostrPubkeys,
            noiseFingerprintsAndPeerIDs: peerKeys,
            unresolvedAccountNostrPeerIDs: unresolvedAccountNostrPeerIDs
        )
    }

    /// Resolves every conversation peer ID alias that shares this peer's
    /// identity (16-hex short ID, 64-hex Noise key, and linked account Nostr DM
    /// ID) while keeping location-bound GeoDMs isolated.
    private func privatePrivacyAliases(
        for peerID: PeerID,
        ephemeralCandidates: [PeerID]
    ) -> [PeerID] {
        var aliases: Set<PeerID> = [peerID]
        var resolvedNoiseKey = resolveNoiseKeyForPrivacyAliases(
            peerID,
            ephemeralCandidates: ephemeralCandidates,
            allowGroupLookup: true
        )
        var targetFingerprint = getFingerprint(for: peerID)
            ?? storedFingerprint(for: peerID)
            ?? resolvedNoiseKey?.sha256Fingerprint()

        if resolvedNoiseKey == nil, let fingerprint = targetFingerprint {
            resolvedNoiseKey = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint)?.noiseKey
                ?? nostrPeerRouteStore.route(forFingerprint: fingerprint)?.peerNoisePublicKey
                ?? identityManager.getCryptoIdentitiesByPeerIDPrefix(
                    PeerID(str: String(fingerprint.prefix(16)))
                ).first(where: { $0.fingerprint == fingerprint })?.publicKey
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

        let linkedNostrHexes = addLinkedNostrAliases(
            resolvedNoiseKey: resolvedNoiseKey,
            fingerprint: targetFingerprint,
            into: &aliases
        )

        for candidate in ephemeralCandidates where !aliases.contains(candidate) {
            if !linkedNostrHexes.isEmpty,
               let mapped = nostrKeyMapping[candidate],
               let candidateNostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
               linkedNostrHexes.contains(candidateNostrHex) {
                aliases.insert(candidate)
                continue
            }
            if peerID.isGeoDM,
               nostrKeyMapping[peerID] == nil,
               let mapped = nostrKeyMapping[candidate],
               let candidateNostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
               PeerID(nostr_: candidateNostrHex) == peerID {
                aliases.insert(candidate)
                continue
            }
            if let targetFingerprint {
                let candidateFP = getFingerprint(for: candidate)
                    ?? candidate.noiseKey?.sha256Fingerprint()
                    ?? storedFingerprint(for: candidate)
                    ?? resolveNoiseKeyForPrivacyAliases(
                        candidate,
                        ephemeralCandidates: nil,
                        allowGroupLookup: false
                    )?.sha256Fingerprint()
                if candidateFP == targetFingerprint {
                    aliases.insert(candidate)
                }
            } else if (peerID.prefix == .empty && peerID.isShort
                && (candidate.prefix == .empty || candidate.prefix == .noise)
                && candidate.isNoiseKeyHex && candidate.toShort() == peerID)
                || (candidate.prefix == .empty && candidate.isShort
                    && (peerID.prefix == .empty || peerID.prefix == .noise)
                    && peerID.isNoiseKeyHex && peerID.toShort() == candidate) {
                aliases.insert(candidate)
            }
        }

        return Array(aliases)
    }

    private func resolveNoiseKeyForPrivacyAliases(
        _ peerID: PeerID,
        ephemeralCandidates: [PeerID]?,
        allowGroupLookup: Bool
    ) -> Data? {
        if peerID.isGeoDM {
            guard let nostrHex = resolvedNostrHexForAccountAlias(
                peerID,
                ephemeralCandidates: ephemeralCandidates
            ) else {
                return allowGroupLookup ? resolveUniqueNoiseKeyForUnmappedAccountAlias(peerID) : nil
            }
            return resolveNoiseKey(
                forNostrPubkeyHex: nostrHex,
                ephemeralCandidates: ephemeralCandidates,
                allowGroupLookup: allowGroupLookup
            )
        }
        if let direct = peerID.noiseKey
            ?? noisePublicKey(for: peerID)
            ?? cachedStablePeerID(for: peerID)?.noiseKey
            ?? offlineStablePeerID(for: peerID)?.noiseKey {
            return direct
        }
        if peerID.prefix == .empty, peerID.isShort {
            if let known = FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID)?.peerNoisePublicKey
                ?? nostrPeerRouteStore.route(forPeerID: peerID)?.peerNoisePublicKey
                ?? resolveKnownNoiseKey(forShortPeerID: peerID) {
                return known
            }
        }
        if let mapped = nostrKeyMapping[peerID],
           let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
           let mappedKey = resolveNoiseKey(
               forNostrPubkeyHex: nostrHex,
               ephemeralCandidates: ephemeralCandidates,
               allowGroupLookup: allowGroupLookup
           ) {
            return mappedKey
        }
        if let ephemeralCandidates, peerID.prefix == .empty, peerID.isShort {
            let matchingKeys = Set(ephemeralCandidates.compactMap { candidate -> Data? in
                guard (candidate.prefix == .empty || candidate.prefix == .noise),
                      candidate.isNoiseKeyHex,
                      candidate.toShort() == peerID,
                      let noiseKey = candidate.noiseKey,
                      noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
                    return nil
                }
                return noiseKey
            })
            if matchingKeys.count == 1 {
                return matchingKeys.first
            }
        }
        return nil
    }

    private func resolvedNostrHexForAccountAlias(
        _ peerID: PeerID,
        ephemeralCandidates: [PeerID]?
    ) -> String? {
        if let mapped = nostrKeyMapping[peerID] {
            return FavoritesPersistenceService.nostrPubkeyHex(from: mapped)
        }
        guard let ephemeralCandidates else { return nil }
        var matchingHexes: Set<String> = []
        for candidate in ephemeralCandidates {
            if let mapped = nostrKeyMapping[candidate],
               let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
               PeerID(nostr_: hex) == peerID {
                matchingHexes.insert(hex)
            }
            if !candidate.isGeoDM,
               let noiseKey = resolveNoiseKeyForPrivacyAliases(
                   candidate,
                   ephemeralCandidates: nil,
                   allowGroupLookup: false
               ),
               noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
               let mapped = nostrKeyMapping[PeerID(hexData: noiseKey)],
               let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped),
               PeerID(nostr_: hex) == peerID {
                matchingHexes.insert(hex)
            }
        }
        return matchingHexes.count == 1 ? matchingHexes.first : nil
    }

    private func resolveNoiseKey(
        forNostrPubkeyHex nostrHex: String,
        ephemeralCandidates: [PeerID]?,
        allowGroupLookup: Bool
    ) -> Data? {
        if let favKey = FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: nostrHex) {
            return favKey
        }
        if allowGroupLookup {
            if let hybridKey = hybridAccountDMConversationKey(forNostrPubkey: nostrHex)?.noiseKey {
                return hybridKey
            }
        } else if let routeKey = nostrPeerRouteStore.noisePublicKey(forNostrPubkey: nostrHex) {
            return routeKey
        }
        guard let ephemeralCandidates else { return nil }
        let matchingKeys = Set(ephemeralCandidates.compactMap { candidate -> Data? in
            guard !candidate.isGeoDM,
                  let noiseKey = resolveNoiseKeyForPrivacyAliases(
                      candidate,
                      ephemeralCandidates: nil,
                      allowGroupLookup: false
                  ),
                  noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
                return nil
            }
            let stablePeerID = PeerID(hexData: noiseKey)
            let matchesHex = [nostrKeyMapping[stablePeerID], nostrKeyMapping[candidate]].contains {
                guard let mapped = $0 else { return false }
                return FavoritesPersistenceService.nostrPubkeyHex(from: mapped) == nostrHex
            }
            guard matchesHex else {
                return nil
            }
            return noiseKey
        })
        return matchingKeys.count == 1 ? matchingKeys.first : nil
    }

    private func resolveUniqueNoiseKeyForUnmappedAccountAlias(_ peerID: PeerID) -> Data? {
        guard peerID.isGeoDM,
              geoDMGeohashByPeerID[peerID] == nil,
              nostrKeyMapping[peerID] == nil else {
            return nil
        }
        var matches: Set<Data> = []
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites {
            if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey),
               PeerID(nostr_: hex) == peerID {
                matches.insert(noiseKey)
            }
        }
        for (noiseKey, route) in nostrPeerRouteStore.routes {
            if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex),
               PeerID(nostr_: hex) == peerID {
                matches.insert(noiseKey)
            }
        }
        for group in groupStore.groups {
            for member in group.members {
                if let verified = verifiedGroupMemberDirectNostrRoute(for: member, in: group),
                   PeerID(nostr_: verified.pubkeyHex) == peerID {
                    matches.insert(verified.noisePublicKey)
                }
            }
        }
        return matches.count == 1 ? matches.first : nil
    }

    @discardableResult
    private func addLinkedNostrAliases(
        resolvedNoiseKey: Data?,
        fingerprint: String?,
        into aliases: inout Set<PeerID>
    ) -> Set<String> {
        var nostrHexes: Set<String> = []
        for alias in aliases {
            guard !(alias.isGeoDM && geoDMGeohashByPeerID[alias] != nil) else { continue }
            if let mapped = nostrKeyMapping[alias],
               let hex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
                nostrHexes.insert(hex)
            }
        }
        if let noiseKey = resolvedNoiseKey,
           let groupNostr = verifiedGroupMemberNostrPubkeyHex(forNoiseKey: noiseKey),
           let hex = FavoritesPersistenceService.nostrPubkeyHex(from: groupNostr) {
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
            guard geoDMGeohashByPeerID[accountPeerID] == nil else { continue }
            if let mapped = nostrKeyMapping[accountPeerID],
               FavoritesPersistenceService.nostrPubkeyHex(from: mapped) != hex {
                continue
            }
            aliases.insert(accountPeerID)
        }
        return nostrHexes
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
