import BitFoundation
import Combine
import Foundation

/// Remote peer currently streaming a live voice burst in a DM.
struct LiveVoiceTalker: Equatable {
    let peerID: PeerID
    let nickname: String
}

/// The narrow surface `ChatLiveVoiceCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// async live-voice tasks can never trap on owner teardown.
@MainActor
protocol ChatLiveVoiceContext: AnyObject {
    var nickname: String { get }
    var myPeerID: PeerID { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var isAppActive: Bool { get }
    var sendReadReceiptsEnabled: Bool { get }
    /// Whether the public mesh timeline is what's on screen (autoplay gate
    /// for public bursts).
    var isViewingPublicMeshTimeline: Bool { get }
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func resolveNickname(for peerID: PeerID) -> String
    /// Routes an inbound private message through the full pipeline
    /// (store append, unread state, notification, read receipt).
    func handlePrivateMessage(_ message: BitchatMessage)
    /// Appends directly to the public mesh timeline, bypassing the batched
    /// public pipeline: a live bubble must be removable when its burst is
    /// canceled or empty, which a pipeline-buffered entry is not (it would
    /// re-commit at the next flush).
    func appendPublicMeshMessage(_ message: BitchatMessage)
    /// Replace-or-append by message ID via the single-writer store intent.
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID)
    /// Replace-or-append by message ID in the public mesh timeline.
    func upsertPublicMeshMessage(_ message: BitchatMessage)
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage?
    /// Records and sends the finalized note's read receipt after a live
    /// bubble adopts its wire-derivable message ID.
    func hasSentReadReceipt(_ messageID: String) -> Bool
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool
    /// Whether the read of `messageID` was recorded with its READ withheld.
    func hasWithheldReadReceipt(_ messageID: String) -> Bool
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool
    /// Removes a message from whichever conversation holds it.
    func removeMessage(withID messageID: String, cleanupFile: Bool)
    /// Publishes who is currently talking live in the public mesh channel
    /// (floor-courtesy indicator on the composer mic), nil when nobody is.
    func setActivePublicVoiceTalker(_ nickname: String?)
    /// Publishes who is currently talking live in a direct message or group, nil when nobody is.
    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?)
    /// Verifies that `senderPeerID` belongs to `groupID` and returns the
    /// group's virtual `PeerID`, or `nil` if unknown/unauthorized.
    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID?
    /// Appends an inbound live voice bubble into a group conversation, marking
    /// unread and notifying if the user isn't currently viewing that group.
    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID)
    /// Stable preference key for per-chat live voice auto-listen rules.
    func autoListenPolicyKey(for peerID: PeerID) -> String
    /// Legacy alias keys to consult for pre-migration per-chat auto-listen rules.
    func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String]
    /// Whether notifications/audio are muted for this conversation.
    func isConversationMutedForLiveVoice(_ peerID: PeerID) -> Bool
    /// Whether `peerID`'s conversation still contains a message with `messageID`
    /// (used to avoid resurrecting rows cleared while a remote upgrade downloaded).
    func containsPrivateMessage(withID messageID: String, in peerID: PeerID) -> Bool
    /// Resolves the current direct conversation key holding `messageID` (e.g.
    /// after a short-ID chat migrated to a 64-hex Noise key on disconnect).
    func directConversationPeerID(containingMessageID messageID: String) -> PeerID?
    /// Current delivery status of `messageID` in the conversation store, if any.
    func deliveryStatus(forMessageID messageID: String) -> DeliveryStatus?
    /// Whether `peerID` (DM contact or private group) is trusted for automatic
    /// encrypted remote-media upgrades without an explicit tap.
    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool
    /// Whether decrypted remote media for `peerID` may be written to disk
    /// (false in Stealth Mode, when local history is disabled, or in
    /// `.ephemeral` `duration == 0` conversations).
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool
    /// Currently pinned iOS Lock-Screen / Dynamic Island Push-to-Talk target, if any.
    var pinnedSystemPTTTarget: VoiceNoteTarget? { get }
    /// Publishes whenever the pinned Lock-Screen PTT channel changes or activates.
    var systemPTTTargetChanges: AnyPublisher<Void, Never>? { get }
    /// Reports the active remote speaker nickname for the pinned Lock-Screen PTT channel.
    func reportSystemPTTRemoteSpeaker(_ nickname: String?)
    /// Leaves any active Lock-Screen PTT channel (for example during panic wipe).
    func leaveSystemPTTChannel()
}

extension ChatLiveVoiceContext {
    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?) {}
    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID? { nil }
    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID) {}
    func isConversationMutedForLiveVoice(_ peerID: PeerID) -> Bool { false }
    func containsPrivateMessage(withID messageID: String, in peerID: PeerID) -> Bool { true }
    func directConversationPeerID(containingMessageID messageID: String) -> PeerID? { nil }
    func deliveryStatus(forMessageID messageID: String) -> DeliveryStatus? { nil }
    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool { false }
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool { false }
    var pinnedSystemPTTTarget: VoiceNoteTarget? { nil }
    var systemPTTTargetChanges: AnyPublisher<Void, Never>? { nil }
    func reportSystemPTTRemoteSpeaker(_ nickname: String?) {}
    func leaveSystemPTTChannel() {}
}

extension ChatViewModel: ChatLiveVoiceContext {
    var isViewingPublicMeshTimeline: Bool {
        selectedPrivateChatPeer == nil && activeChannel == .mesh
    }

    func appendPublicMeshMessage(_ message: BitchatMessage) {
        _ = appendPublicMessage(message, to: ConversationID(channelID: .mesh))
    }

    func upsertPublicMeshMessage(_ message: BitchatMessage) {
        conversations.upsertByID(message, in: ConversationID(channelID: .mesh))
    }

    func setActivePublicVoiceTalker(_ nickname: String?) {
        if activePublicVoiceTalker != nickname {
            activePublicVoiceTalker = nickname
        }
    }

    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?) {
        if activeDirectVoiceTalker != talker {
            activeDirectVoiceTalker = talker
        }
    }

    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID? {
        guard let group = groupStore.group(withID: groupID),
              let fingerprint = meshFingerprint(for: senderPeerID),
              group.isMember(fingerprint: fingerprint) else {
            return nil
        }
        return group.peerID
    }

    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID) {
        _ = appendPrivateMessage(message, to: groupPeerID)
        let isViewing = isAppActive && selectedPrivateChatPeer == groupPeerID
        if !isViewing {
            markPrivateChatUnread(groupPeerID, firstUnreadMessageID: message.id)
            let groupName = groupStore.group(for: groupPeerID)?.name ?? groupPeerID.id
            notifyGroupMessage(
                from: message.sender,
                groupName: groupName,
                message: message.content,
                groupPeerID: groupPeerID,
                isCatchUp: false
            )
        }
    }

    private func isAutoListenEligibleNoisePeer(_ peerID: PeerID) -> Bool {
        guard !peerID.isGroup,
              peerID.prefix == .empty || peerID.prefix == .noise else {
            return false
        }
        // Reject malformed 64-byte strings (for example "0x...") before
        // `PeerID.noiseKey` / `toShort()` can strip prefixes or decode partial bytes.
        return peerID.bare.utf8.count != 64 || peerID.isNoiseKeyHex
    }

    private func resolvedAutoListenNoiseKey(for peerID: PeerID) -> Data? {
        guard isAutoListenEligibleNoisePeer(peerID) else { return nil }
        if peerID.isNoiseKeyHex,
           let directKey = peerID.noiseKey,
           directKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return directKey
        }
        if let liveKey = noisePublicKey(for: peerID),
           liveKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return liveKey
        }
        guard peerID.prefix == .empty, peerID.isShort else { return nil }
        if let cached = cachedStablePeerID(for: peerID),
           cached.prefix == .empty || cached.prefix == .noise,
           cached.isNoiseKeyHex,
           let cachedKey = cached.noiseKey,
           cachedKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return cachedKey
        }
        var uniqueOfflineKeys: Set<Data> = []
        for identity in identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
        where identity.publicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            uniqueOfflineKeys.insert(identity.publicKey)
        }
        for noiseKey in FavoritesPersistenceService.shared.favorites.keys
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
            && PeerID(publicKey: noiseKey) == peerID {
            uniqueOfflineKeys.insert(noiseKey)
        }
        for noiseKey in nostrPeerRouteStore.routes.keys
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
            && PeerID(publicKey: noiseKey) == peerID {
            uniqueOfflineKeys.insert(noiseKey)
        }
        return uniqueOfflineKeys.count == 1 ? uniqueOfflineKeys.first : nil
    }

    func autoListenPolicyKey(for peerID: PeerID) -> String {
        guard isAutoListenEligibleNoisePeer(peerID) else {
            return peerID.id
        }
        if peerID.isNoiseKeyHex,
           let directKey = peerID.noiseKey,
           directKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return directKey.sha256Fingerprint()
        }
        return getFingerprint(for: peerID)
            ?? resolvedAutoListenNoiseKey(for: peerID)?.sha256Fingerprint()
            ?? peerID.id
    }

    func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String] {
        guard isAutoListenEligibleNoisePeer(peerID) else { return [] }
        let canonicalKey = autoListenPolicyKey(for: peerID)
        var candidates: [String] = []
        func appendIfDistinct(_ key: String) {
            guard !key.isEmpty, key != canonicalKey, !candidates.contains(key) else { return }
            candidates.append(key)
        }
        appendIfDistinct(peerID.id)
        if let noiseKey = resolvedAutoListenNoiseKey(for: peerID) {
            appendIfDistinct(PeerID(hexData: noiseKey).id)
            appendIfDistinct(PeerID(publicKey: noiseKey).id)
        }
        return candidates
    }

    func isConversationMutedForLiveVoice(_ peerID: PeerID) -> Bool {
        isConversationMuted(for: peerID)
    }

    func containsPrivateMessage(withID messageID: String, in peerID: PeerID) -> Bool {
        privateMessages(for: peerID).contains { $0.id == messageID }
    }

    func directConversationPeerID(containingMessageID messageID: String) -> PeerID? {
        conversations.directPeerID(forMessageID: messageID)
    }

    var pinnedSystemPTTTarget: VoiceNoteTarget? {
        #if os(iOS)
        systemPTTChannelManager.activeChannel?.target
        #else
        nil
        #endif
    }

    var systemPTTTargetChanges: AnyPublisher<Void, Never>? {
        #if os(iOS)
        ChatLiveVoiceCoordinator.systemPTTTargetChanges(for: systemPTTChannelManager)
        #else
        nil
        #endif
    }

    func reportSystemPTTRemoteSpeaker(_ nickname: String?) {
        systemPTTChannelManager.reportRemoteSpeaker(nickname)
    }

    func leaveSystemPTTChannel() {
        systemPTTChannelManager.leaveCurrentChannel(abortActiveCapture: true)
    }

    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool {
        if peerID.isGeoDM || peerID.isGeoChat {
            return false
        }
        if peerID.isGroup {
            guard let group = groupStore.group(for: peerID) else {
                return false
            }
            if group.creatorFingerprint == myNoiseFingerprint()
                || groupStore.isLocallyParticipated(groupID: group.groupID) {
                return true
            }
            return FavoritesPersistenceService.shared.favorite(forFingerprint: group.creatorFingerprint)?.relationship.isFavorite == true
        }
        if let noiseKey = peerID.noiseKey,
           FavoritesPersistenceService.shared.isFavorite(noiseKey) {
            return true
        }
        if FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID.toShort())?.isFavorite == true {
            return true
        }
        if let fingerprint = getFingerprint(for: peerID),
           isVerifiedFingerprint(fingerprint) {
            return true
        }
        return false
    }
}

/// Where a live voice burst lives: a Noise DM, a mesh group, or the public mesh timeline.
enum VoiceBurstScope: Hashable {
    case directMessage
    case group(PeerID)
    case publicMesh
}
