import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatTransportEventCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap (see `ChatTransportEventCoordinatorContextTests`).
///
/// Give no member a default body: a missing `ChatViewModel` member must
/// fail the build, not become a silent no-op.
@MainActor
protocol ChatTransportEventContext: ChatAccountConversationMigrationContext {
    // MARK: Connection & chat state
    var nickname: String { get }
    var selectedPrivateChatPeer: PeerID? { get }
    /// Forgets that read receipts were sent for `ids` so READ acks can be
    /// re-sent after the peer reconnects. (Single mutation path for the
    /// owner's `sentReadReceipts`; this coordinator never reads the raw set.)
    func unmarkReadReceiptsSent(_ ids: [String])

    // MARK: Inbound message handling
    func isMessageBlocked(_ message: BitchatMessage) -> Bool
    func handlePrivateMessage(_ message: BitchatMessage)
    /// `radioCopyTag` is the tag of the authenticated radio packet that
    /// carried `message`, when the transport delivered one with it.
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage, radioCopyTag: String?) -> Bool
    func checkForMentions(_ message: BitchatMessage)
    func sendHapticFeedback(for message: BitchatMessage)
    func parseMentions(from content: String) -> [String]

    // MARK: Peer identity & sessions
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    /// The peer's current entry in the unified peer service, if known.
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer?
    func resolveNickname(for peerID: PeerID) -> String
    /// Resolves the peer's Noise static key from the active Noise session, if any.
    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data?
    func cacheStablePeerID(_ stablePeerID: PeerID, for shortPeerID: PeerID)
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID?

    // MARK: Routing & acknowledgements
    func flushRouterOutbox(for peerID: PeerID)
    /// Immediately fails over any unacked outbox entries for `peerIDAliases`
    /// onto an alternate prompt transport (e.g. Nostr) when a mesh link drops.
    func failOverRouterOutboxAfterMeshDisconnect(for peerIDAliases: [PeerID])
    /// Re-runs the read-receipt pass if the user is actively viewing a direct
    /// chat for one of `peerIDAliases`, so receipts deferred while offline
    /// leave as soon as the peer reconnects.
    func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID])
    /// Offer queued mail for *other* peers to this newly connected courier.
    func retryCourierDeposits(via peerID: PeerID)
    func sendMeshDeliveryAck(for messageID: String, to peerID: PeerID)

    // MARK: Delivery status
    /// Applies an authenticated receipt to the message only when it belongs
    /// to the supplied peer conversation aliases. Returns `false` for an
    /// unknown ID, wrong peer, or rejected status transition.
    @discardableResult
    func applyAcknowledgedMessageDeliveryStatus(
        _ messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>
    ) -> Bool
    func deliveryStatus(for messageID: String) -> DeliveryStatus?

    // MARK: Verification payloads
    func handleVerifyChallengePayload(from peerID: PeerID, payload: Data)
    func handleVerifyResponsePayload(from peerID: PeerID, payload: Data)

    // MARK: Live voice (push-to-talk)
    func handleVoiceFramePayload(from peerID: PeerID, payload: Data, timestamp: Date)

    // MARK: Group payloads (creator-signed state over Noise)
    func handleGroupInvitePayload(from peerID: PeerID, payload: Data)
    func handleGroupKeyUpdatePayload(from peerID: PeerID, payload: Data)
    func handleNostrRouteExchangePayload(from peerID: PeerID, payload: Data)
    func handleVouchPayload(from peerID: PeerID, payload: Data)
    /// Clears the per-connection Nostr route exchange sent guard on disconnect
    /// so a subsequent BLE reconnect can retry if either side missed the exchange.
    func clearNostrRouteExchangeSent(for peerNoiseKey: Data)
}

extension ChatViewModel: ChatTransportEventContext {
    // `isConnected`, `nickname`, `myPeerID`, `privateMessages(for:)`,
    // `unreadPrivateMessages`, `selectedPrivateChatPeer`,
    // the inbound message handlers, `isPeerBlocked(_:)`,
    // `parseMentions(from:)`, `resolveNickname(for:)`,
    // `cacheStablePeerID(_:for:)`, and `cachedStablePeerID(for:)` are shared
    // requirements with the other contexts or satisfied by existing
    // `ChatViewModel` members. The single-writer intent op
    // `unmarkReadReceiptsSent(_:)` lives next to its backing state in
    // `ChatViewModel`. The members below flatten nested service accesses into
    // intent-named calls.

    func unifiedPeer(for peerID: PeerID) -> BitchatPeer? {
        unifiedPeerService.getPeer(by: peerID)
    }

    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? {
        meshService.noiseSessionPublicKeyData(for: peerID)
    }

    func flushRouterOutbox(for peerID: PeerID) {
        messageRouter.flushOutbox(for: peerID)
    }

    func failOverRouterOutboxAfterMeshDisconnect(for peerIDAliases: [PeerID]) {
        messageRouter.failOverOutbox(for: peerIDAliases, excluding: meshService)
    }

    func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID]) {
        guard isAppActive, let selected = selectedPrivateChatPeer else { return }
        let aliasSet = Set(peerIDAliases)
        let shortAliases = Set(peerIDAliases.map { $0.toShort() })
        if aliasSet.contains(selected) || shortAliases.contains(selected.toShort()) {
            markPrivateMessagesAsRead(from: selected)
        }
    }

    func retryCourierDeposits(via peerID: PeerID) {
        messageRouter.courierBecameAvailable(peerID)
    }

    func sendMeshDeliveryAck(for messageID: String, to peerID: PeerID) {
        if messageRouter.sendDeliveryAck(for: messageID, to: peerID) {
            return
        }
        // Courier/bridge-opened private messages arriving while the sender is
        // off-mesh and Nostr relays are disconnected cannot emit a DELIVERED
        // ACK yet. Track the message ID so a subsequent live NIP-17 replay
        // emits the owed DELIVERED ACK instead of treating it as already-ACKed.
        if conversations.directPeerID(forMessageID: messageID) != nil,
           !sentGeoDeliveryAcks.contains(where: { $0.messageID == messageID }) {
            recordPendingPushHandoffAck(messageID)
        }
    }

    @discardableResult
    func applyAcknowledgedMessageDeliveryStatus(
        _ messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>
    ) -> Bool {
        deliveryCoordinator.updateAcknowledgedMessageDeliveryStatus(
            messageID,
            status: status,
            from: peerIDAliases
        )
    }

    func deliveryStatus(for messageID: String) -> DeliveryStatus? {
        deliveryCoordinator.deliveryStatus(for: messageID)
    }

    func handleVerifyChallengePayload(from peerID: PeerID, payload: Data) {
        verificationCoordinator.handleVerifyChallengePayload(from: peerID, payload: payload)
    }

    func handleVerifyResponsePayload(from peerID: PeerID, payload: Data) {
        verificationCoordinator.handleVerifyResponsePayload(from: peerID, payload: payload)
    }

    // `handleVoiceFramePayload(from:payload:timestamp:)` lives in
    // ChatViewModel+PrivateChat.swift next to the rest of the live-voice
    // surface.

    func handleGroupInvitePayload(from peerID: PeerID, payload: Data) {
        groupCoordinator.handleGroupInvitePayload(from: peerID, payload: payload)
    }

    func handleGroupKeyUpdatePayload(from peerID: PeerID, payload: Data) {
        groupCoordinator.handleGroupKeyUpdatePayload(from: peerID, payload: payload)
    }

    func handleNostrRouteExchangePayload(from peerID: PeerID, payload: Data) {
        privateConversationCoordinator.handleNostrRouteExchangePayload(from: peerID, payload: payload)
    }

    func handleVouchPayload(from peerID: PeerID, payload: Data) {
        vouchCoordinator.handleVouchPayload(from: peerID, payload: payload)
    }

    func clearNostrRouteExchangeSent(for peerNoiseKey: Data) {
        privateConversationCoordinator.clearNostrRouteExchangeSent(for: peerNoiseKey)
    }
}

final class ChatTransportEventCoordinator {
    private weak var context: (any ChatTransportEventContext)?

    init(context: any ChatTransportEventContext) {
        self.context = context
    }

    /// Typed transport events already arrive on the main actor. Handle them
    /// synchronously so observers see the ConversationStore mutation before
    /// the transport completes delivery.
    @MainActor
    @discardableResult
    func didReceiveMessageSynchronously(_ message: BitchatMessage) -> Bool {
        guard let context else { return false }
        return handleReceivedMessage(message, in: context)
    }

    @MainActor
    func didReceivePublicMessageSynchronously(
        from peerID: PeerID,
        nickname: String,
        content: String,
        timestamp: Date,
        messageID: String?,
        radioCopyTag: String?
    ) {
        guard let context else { return }
        handlePublicMessage(
            from: peerID,
            nickname: nickname,
            content: content,
            timestamp: timestamp,
            messageID: messageID,
            radioCopyTag: radioCopyTag,
            in: context
        )
    }

    @MainActor
    func didReceiveNoisePayloadSynchronously(
        from peerID: PeerID,
        type: NoisePayloadType,
        payload: Data,
        timestamp: Date
    ) {
        guard let context else { return }
        handleNoisePayload(
            from: peerID,
            type: type,
            payload: payload,
            timestamp: timestamp,
            in: context
        )
    }

    @MainActor
    func didConnectToPeerSynchronously(_ peerID: PeerID) {
        guard let context else { return }
        SecureLogger.debug("🤝 Peer connected: \(peerID)", category: .session)

        var aliases = [peerID]
        if let peer = context.unifiedPeer(for: peerID),
           peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let stablePeerID = PeerID(hexData: peer.noisePublicKey)
            context.cacheStablePeerID(stablePeerID, for: peerID)
            if stablePeerID != peerID {
                aliases.append(stablePeerID)
            }
        }

        context.flushRouterOutbox(for: peerID)
        context.retryCourierDeposits(via: peerID)
        context.retryPendingReadReceiptsIfViewing(peerIDAliases: aliases)
    }

    @MainActor
    func didDisconnectFromPeerSynchronously(_ peerID: PeerID) {
        guard let context else { return }
        SecureLogger.debug("👋 Peer disconnected: \(peerID)", category: .session)

        var stablePeerID = context.cachedStablePeerID(for: peerID)
        if let cached = stablePeerID, !cached.isNoiseKeyHex {
            stablePeerID = nil
        }
        if stablePeerID == nil,
           let key = context.noiseSessionPublicKeyData(for: peerID),
           key.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let derivedPeerID = PeerID(hexData: key)
            context.cacheStablePeerID(derivedPeerID, for: peerID)
            stablePeerID = derivedPeerID
        }
        if stablePeerID == nil,
           let peer = context.unifiedPeer(for: peerID),
           peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let derivedPeerID = PeerID(hexData: peer.noisePublicKey)
            context.cacheStablePeerID(derivedPeerID, for: peerID)
            stablePeerID = derivedPeerID
        }

        // Capture recent incoming message IDs BEFORE migrating the selected
        // conversation (migration removes the short-ID chat), and bound the
        // retry window so a disconnect never triggers a full-history receipt
        // burst for older already-acknowledged messages on reconnect.
        let retryCutoff = Date().addingTimeInterval(
            -TransportConfig.bleReadReceiptDisconnectRetryWindowSeconds
        )
        let recentReceiptIDs = context.privateMessages(for: peerID)
            .filter { $0.senderPeerID == peerID && $0.timestamp >= retryCutoff }
            .map(\.id)

        if context.selectedPrivateChatPeer == peerID, let stablePeerID {
            context.migrateAccountConversation(from: peerID, to: stablePeerID)
        }

        if !recentReceiptIDs.isEmpty {
            context.unmarkReadReceiptsSent(recentReceiptIDs)
        }

        var aliases = [peerID]
        if let stablePeerID, stablePeerID != peerID {
            aliases.append(stablePeerID)
        }
        if let peerNoiseKey = stablePeerID?.noiseKey {
            context.clearNostrRouteExchangeSent(for: peerNoiseKey)
        }
        TriBandRadioCoordinator.shared.handlePeerDisconnected(peerID)
        context.failOverRouterOutboxAfterMeshDisconnect(for: aliases)
        context.retryPendingReadReceiptsIfViewing(peerIDAliases: aliases)
    }
}

private extension ChatTransportEventCoordinator {
    @MainActor
    func handlePublicMessage(
        from peerID: PeerID,
        nickname: String,
        content: String,
        timestamp: Date,
        messageID: String?,
        radioCopyTag: String?,
        in context: any ChatTransportEventContext
    ) {
        let normalized = content.trimmed
        let mentions = context.parseMentions(from: normalized)
        let message = BitchatMessage(
            id: messageID,
            sender: nickname,
            content: normalized,
            timestamp: timestamp,
            isRelay: false,
            originalSender: nil,
            isPrivate: false,
            recipientNickname: nil,
            senderPeerID: peerID,
            mentions: mentions.isEmpty ? nil : mentions
        )

        if context.handlePublicMessage(message, radioCopyTag: radioCopyTag) {
            context.checkForMentions(message)
            context.sendHapticFeedback(for: message)
        }
    }

    @MainActor
    @discardableResult
    func handleReceivedMessage(
        _ message: BitchatMessage,
        in context: any ChatTransportEventContext
    ) -> Bool {
        guard !context.isMessageBlocked(message) else { return false }
        guard !message.content.trimmed.isEmpty || message.isPrivate else { return false }

        if message.isPrivate {
            context.handlePrivateMessage(message)
            context.sendHapticFeedback(for: message)
        } else if context.handlePublicMessage(message, radioCopyTag: nil) {
            context.checkForMentions(message)
            context.sendHapticFeedback(for: message)
        }
        return true
    }

    @MainActor
    func handleNoisePayload(
        from peerID: PeerID,
        type: NoisePayloadType,
        payload: Data,
        timestamp: Date,
        in context: any ChatTransportEventContext
    ) {
        switch type {
        case .privateMessage:
            guard let packet = PrivateMessagePacket.decode(from: payload) else { return }

            guard !context.isPeerBlocked(peerID) else {
                SecureLogger.debug("🚫 Ignoring Noise payload from blocked peer: \(peerID)", category: .security)
                return
            }

            let senderName = context.unifiedPeer(for: peerID)?.nickname ?? "Unknown"
            let mentions = context.parseMentions(from: packet.content)
            let message = BitchatMessage(
                id: packet.messageID,
                sender: senderName,
                content: packet.content,
                timestamp: timestamp,
                isRelay: false,
                originalSender: nil,
                isPrivate: true,
                recipientNickname: context.nickname,
                senderPeerID: peerID,
                mentions: mentions.isEmpty ? nil : mentions
            )
            context.handlePrivateMessage(message)
            context.sendMeshDeliveryAck(for: packet.messageID, to: peerID)

        case .delivered:
            guard let messageID = String(data: payload, encoding: .utf8) else { return }

            let name = deliveryStatusName(for: peerID, in: context)
            let didUpdate = context.applyAcknowledgedMessageDeliveryStatus(
                messageID,
                status: .delivered(to: name, at: Date()),
                from: receiptPeerAliases(for: peerID, in: context)
            )

            if !didUpdate {
                if case .read? = context.deliveryStatus(for: messageID) {
                    SecureLogger.debug("📬 Ignored stale delivered ACK for already-read message id=\(messageID.prefix(8))… from \(peerID.id.prefix(8))…", category: .session)
                } else {
                    SecureLogger.debug("📬 Delivered ACK for unknown message id=\(messageID.prefix(8))… from \(peerID.id.prefix(8))…", category: .session)
                }
            }

        case .readReceipt:
            guard let messageID = String(data: payload, encoding: .utf8) else { return }

            let name = deliveryStatusName(for: peerID, in: context)
            let didUpdate = context.applyAcknowledgedMessageDeliveryStatus(
                messageID,
                status: .read(by: name, at: Date()),
                from: receiptPeerAliases(for: peerID, in: context)
            )

            if !didUpdate {
                SecureLogger.debug("📖 Read receipt for unknown message id=\(messageID.prefix(8))… from \(peerID.id.prefix(8))…", category: .session)
            }

        case .verifyChallenge:
            guard !context.isPeerBlocked(peerID) else { return }
            context.handleVerifyChallengePayload(from: peerID, payload: payload)

        case .verifyResponse:
            guard !context.isPeerBlocked(peerID) else { return }
            context.handleVerifyResponsePayload(from: peerID, payload: payload)

        case .groupInvite:
            context.handleGroupInvitePayload(from: peerID, payload: payload)

        case .groupKeyUpdate:
            context.handleGroupKeyUpdatePayload(from: peerID, payload: payload)

        case .vouch:
            guard !context.isPeerBlocked(peerID) else { return }
            context.handleVouchPayload(from: peerID, payload: payload)

        case .voiceFrame:
            context.handleVoiceFramePayload(from: peerID, payload: payload, timestamp: timestamp)

        case .privateFile, .authenticatedPeerState:
            // BLEService validates and persists decrypted private files before
            // emitting a normal `.messageReceived` event, and consumes peer
            // state inside the transport. Neither payload crosses this
            // UI-facing typed-payload fallback.
            break

        case .nostrRouteExchange:
            context.handleNostrRouteExchangePayload(from: peerID, payload: payload)

        case .uwbHandshake:
            TriBandRadioCoordinator.shared.handleUWBHandshakePayload(payload, from: peerID)

        case .wifiBulkOffer:
            TriBandRadioCoordinator.shared.handleWiFiBulkOfferPayload(payload, from: peerID)

        case .wifiBulkAccept:
            TriBandRadioCoordinator.shared.handleWiFiBulkAcceptPayload(payload, from: peerID)
        }
    }

    @MainActor
    func deliveryStatusName(for peerID: PeerID, in context: any ChatTransportEventContext) -> String {
        context.unifiedPeer(for: peerID)?.nickname ?? context.resolveNickname(for: peerID)
    }

    @MainActor
    func receiptPeerAliases(
        for peerID: PeerID,
        in context: any ChatTransportEventContext
    ) -> Set<PeerID> {
        var aliases: Set<PeerID> = [peerID]
        // The active authenticated Noise key is authoritative. A cached
        // ephemeral→stable mapping can predate an identity replacement, so
        // use it only when the live session cannot provide its static key.
        if let keyData = context.noiseSessionPublicKeyData(for: peerID) {
            aliases.insert(PeerID(hexData: keyData))
        } else if let stablePeerID = context.cachedStablePeerID(for: peerID) {
            aliases.insert(stablePeerID)
        }
        return aliases
    }
}
