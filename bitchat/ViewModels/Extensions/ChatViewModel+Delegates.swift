//
// ChatViewModel+Delegates.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation
import SwiftUI
import Combine
import CommonCrypto
import CoreBluetooth
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers


@MainActor
extension ChatViewModel {
    // MARK: - App Lifecycle

    @MainActor
    func setAppActive(_ active: Bool) {
        isAppActive = active
    }

    @MainActor
    func handleDidBecomeActive() {
        isAppActive = true
        lifecycleCoordinator.handleDidBecomeActive()
    }

    @MainActor
    func handleScreenshotCaptured() {
        lifecycleCoordinator.handleScreenshotCaptured()
    }

    /// Save identity state without stopping services (for backgrounding)
    func saveIdentityState() {
        flushPersistedReadReceiptsSynchronously()
        lifecycleCoordinator.saveIdentityState()
    }

    @objc func applicationWillTerminate() {
        flushPersistedReadReceiptsSynchronously()
        lifecycleCoordinator.applicationWillTerminate()
    }

    @MainActor
    func markPrivateMessagesAsRead(from peerID: PeerID) {
        lifecycleCoordinator.markPrivateMessagesAsRead(from: peerID)
    }

    @MainActor
    func getPeerIDForNickname(_ nickname: String) -> PeerID? {
        peerIdentityCoordinator.getPeerIDForNickname(nickname)
    }

    // MARK: - Autocomplete

    func updateAutocomplete(for text: String, cursorPosition: Int) {
        composerCoordinator.updateAutocomplete(for: text, cursorPosition: cursorPosition)
    }

    func completeNickname(_ nickname: String, in text: inout String) -> Int {
        composerCoordinator.completeNickname(nickname, in: &text)
    }

    // MARK: - Message Formatting

    @MainActor
    func formatMessageAsText(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatMessageAsText(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    @MainActor
    func formatMessageHeader(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatMessageHeader(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    @MainActor
    func formatMessageBody(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatMessageBody(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    @MainActor
    func formatModernSenderName(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme? = nil) -> AttributedString {
        messageFormatter.formatModernSenderName(message, colorScheme: colorScheme, theme: theme ?? currentTheme)
    }

    // MARK: - Noise Protocol Support

    @MainActor
    func updateEncryptionStatusForPeers() {
        peerIdentityCoordinator.updateEncryptionStatusForPeers()
    }

    @MainActor
    func updateEncryptionStatus(for peerID: PeerID) {
        peerIdentityCoordinator.updateEncryptionStatus(for: peerID)
    }

    @MainActor
    func getEncryptionStatus(for peerID: PeerID) -> EncryptionStatus {
        peerIdentityCoordinator.getEncryptionStatus(for: peerID)
    }

    // Clear caches when data changes
    @MainActor
    func invalidateEncryptionCache(for peerID: PeerID? = nil) {
        peerIdentityCoordinator.invalidateEncryptionCache(for: peerID)
    }

    // MARK: - Message Handling

    /// Invalidates the derived `messages` cache and notifies observers.
    /// (Formerly pulled the channel's timeline into a stored `messages`
    /// array; `messages` is now derived from the `ConversationStore`, so
    /// only the invalidation remains. The `channel` parameter is kept for
    /// call-site compatibility — every caller passes the active channel.)
    @MainActor
    func refreshVisibleMessages(from channel: ChannelID? = nil) {
        visibleMessagesCache = nil
    }

    /// `true` when a store change touches the active public conversation
    /// (so the derived `messages` cache must be invalidated).
    @MainActor
    func changeAffectsActivePublicConversation(_ change: ConversationChange) -> Bool {
        let activeID = ConversationID(channelID: activeChannel)
        switch change {
        case .appended(let id, _),
             .updated(let id, _),
             .statusChanged(let id, _, _),
             .messageRemoved(let id, _),
             .cleared(let id),
             .removed(let id),
             .unreadChanged(let id, _):
            return id == activeID
        case .migrated(let source, let destination):
            return source == activeID || destination == activeID
        }
    }

    // Public helpers for views to color peers consistently in lists
    @MainActor
    func colorForNostrPubkey(_ pubkeyHexLowercased: String, isDark: Bool) -> Color {
        messageFormatter.colorForNostrPubkey(pubkeyHexLowercased, isDark: isDark)
    }

    @MainActor
    func colorForMeshPeer(id peerID: PeerID, isDark: Bool) -> Color {
        messageFormatter.colorForMeshPeer(id: peerID, isDark: isDark)
    }

    @MainActor
    func colorForPeer(id peerID: PeerID, isDark: Bool) -> Color {
        messageFormatter.colorForPeer(id: peerID, isDark: isDark)
    }

    @MainActor
    func colorForSenderName(_ senderName: String, isDark: Bool) -> Color {
        messageFormatter.colorForSenderName(senderName, isDark: isDark)
    }

    // Clear the current public channel's timeline (visible + persistent buffer)
    @MainActor
    func clearCurrentPublicTimeline() {
        publicConversationCoordinator.clearCurrentPublicTimeline()
    }

    // MARK: - Peer Lookup Helpers

    func getPeer(byID peerID: PeerID) -> BitchatPeer? {
        return peerIndex[peerID]
    }

    @MainActor
    func getFingerprint(for peerID: PeerID) -> String? {
        peerIdentityCoordinator.getFingerprint(for: peerID)
    }

    /// Helper to resolve nickname for a peer ID through various sources
    @MainActor
    func resolveNickname(for peerID: PeerID) -> String {
        peerIdentityCoordinator.resolveNickname(for: peerID)
    }

    @MainActor
    func getMyFingerprint() -> String {
        peerIdentityCoordinator.getMyFingerprint()
    }

    @MainActor
    func verifyFingerprint(for peerID: PeerID) {
        verificationCoordinator.verifyFingerprint(for: peerID)
    }

    @MainActor
    func unverifyFingerprint(for peerID: PeerID) {
        verificationCoordinator.unverifyFingerprint(for: peerID)
    }

    @MainActor
    func loadVerifiedFingerprints() {
        verificationCoordinator.loadVerifiedFingerprints()
    }

    @MainActor
    func handleIdentityStateRecovered() {
        unifiedPeerService.refreshPeers()
        loadVerifiedFingerprints()
        for peerID in Array(peerIdentityStore.encryptionStatuses.keys) {
            updateEncryptionStatus(for: peerID)
        }
        updateEncryptionStatusForPeers()
        vouchCoordinator.vouchToConnectedVerifiedPeers()
        syncDirectNostrRoutes()
        notifyPeerTrustChanged()
    }

    func setupNoiseCallbacks() {
        verificationCoordinator.setupNoiseCallbacks()
        vouchCoordinator.setupNoiseCallbacks()
        meshService.addPeerAuthenticatedObserver { [weak self] peerID, fingerprint in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.privateConversationCoordinator.maybeExchangeNostrRouteOverNoise(with: peerID)
                self.groupCoordinator.replayPendingGroupKeyUpdates(forFingerprint: fingerprint, peerID: peerID)
            }
        }
    }

    @MainActor
    private func replayOrHandshakePendingGroupKeyUpdates(for peerID: PeerID) {
        if let fingerprint = getFingerprint(for: peerID) ?? meshFingerprint(for: peerID) {
            if groupStore.hasPendingKeyDeliveries(forMemberFingerprint: fingerprint)
                || groupCoordinator.hasBufferedGroupMessagesAwaitingAdmin(fingerprint: fingerprint) {
                groupCoordinator.replayPendingGroupKeyUpdates(forFingerprint: fingerprint, peerID: peerID)
            }
            return
        }
        let matchingPending = groupStore.pendingKeyDeliveryFingerprints(matchingShortPeerID: peerID)
        let matchingAdmins = groupCoordinator.adminFingerprintsAwaitingKeySync(matchingShortPeerID: peerID)
        if !matchingPending.isEmpty || !matchingAdmins.isEmpty {
            meshService.triggerHandshake(with: peerID)
        }
    }

    /// Whether the fingerprint currently counts as vouched (≥1 valid vouch
    /// from a voucher I verified, and no explicit verification of mine).
    @MainActor
    func isVouchedFingerprint(_ fingerprint: String) -> Bool {
        identityManager.isVouched(fingerprint: fingerprint)
    }

    // MARK: - Command Handling

    /// Processes IRC-style commands starting with '/'.
    /// - Parameter command: The full command string including the leading slash
    /// - Note: Supports commands like /msg, /who, /slap, /clear, /help
    @MainActor
    func handleCommand(_ command: String) {
        let result = commandProcessor.process(command)

        switch result {
        case .success(let message):
            if let msg = message {
                addCommandOutput(msg)
            }
        case .error(let message):
            addCommandOutput(message)
        case .handled:
            // Command was handled, no message needed
            break
        }
    }

    /// Command output belongs in the conversation where the user typed the
    /// command; the public timeline is invisible while a DM is open. The DM
    /// selection is read *after* processing so commands that switch chats
    /// (`/msg`) print into the conversation they just opened.
    @MainActor
    func addCommandOutput(_ content: String) {
        if let peerID = selectedPrivateChatPeer {
            addLocalPrivateSystemMessage(content, to: peerID)
        } else {
            addSystemMessage(content)
        }
    }

    /// Origin conversation for deferred command output, captured when the
    /// command is issued (before any async work starts).
    @MainActor
    func currentCommandDestination() -> CommandOutputDestination {
        if let peerID = selectedPrivateChatPeer {
            return .privateChat(peerID)
        }
        // Deferring commands (/ping) are rejected in geohash channels, so a
        // non-DM origin is always the #mesh timeline.
        return .meshTimeline
    }

    /// Routes deferred command output (async /ping results) into the
    /// conversation captured at issue time, immune to chat switches in the
    /// meantime. A DM result lands in the origin chat's history even if that
    /// chat is no longer selected (or was cleared — it then reappears as the
    /// first message when the chat is reopened).
    @MainActor
    func addCommandOutput(_ content: String, to destination: CommandOutputDestination) {
        switch destination {
        case .privateChat(let peerID):
            addLocalPrivateSystemMessage(content, to: peerID)
        case .meshTimeline:
            publicConversationCoordinator.addMeshOnlySystemMessage(content)
        }
    }

    // MARK: - Message Reception

    @MainActor
    func didReceiveTransportEvent(_ event: TransportEvent) {
        switch event {
        case .messageReceived(let message):
            _ = didReceiveTransportMessageSynchronously(message)

        case let .publicMessageReceived(
            peerID,
            nickname,
            content,
            timestamp,
            messageID,
            radioCopyTag
        ):
            transportEventCoordinator.didReceivePublicMessageSynchronously(
                from: peerID,
                nickname: nickname,
                content: content,
                timestamp: timestamp,
                messageID: messageID,
                radioCopyTag: radioCopyTag
            )

        case let .noisePayloadReceived(peerID, type, payload, timestamp):
            transportEventCoordinator.didReceiveNoisePayloadSynchronously(
                from: peerID,
                type: type,
                payload: payload,
                timestamp: timestamp
            )

        case let .groupMessageReceived(payload, timestamp):
            groupCoordinator.handleGroupMessagePayload(
                payload,
                timestamp: timestamp
            )

        case let .publicVoiceFrameReceived(
            peerID,
            nickname,
            payload,
            timestamp
        ):
            liveVoiceCoordinator.handlePublicVoiceFramePayload(
                from: peerID,
                nickname: nickname,
                payload: payload,
                timestamp: timestamp
            )

        case .peerConnected(let peerID):
            transportEventCoordinator.didConnectToPeerSynchronously(peerID)
            mediaTransferCoordinator.peerDidReconnect(peerID)
            replayOrHandshakePendingGroupKeyUpdates(for: peerID)
            groupCoordinator.flushPendingMeshDeliveries()

        case .peerDisconnected(let peerID):
            transportEventCoordinator.didDisconnectFromPeerSynchronously(peerID)
            mediaTransferCoordinator.peerDidDisconnect(peerID)

        case .peerListUpdated(let peers):
            peerListCoordinator.didUpdatePeerListSynchronously(peers)
            messageRouter.flushUnsentMeshMessages(for: peers, via: meshService)
            // A peer-list update follows every verified announce, which is
            // where a peer's `.vouch` capability actually arrives.
            vouchCoordinator.peersUpdated(peers)
            for peerID in peers {
                replayOrHandshakePendingGroupKeyUpdates(for: peerID)
            }
            groupCoordinator.flushPendingMeshDeliveries()

        case let .messageDeliveryStatusUpdated(messageID, status):
            deliveryCoordinator.didUpdateMessageDeliveryStatus(
                messageID,
                status: status
            )

        case .readReceiptEvicted(let messageID):
            unmarkReadReceiptsSent([messageID])

        case .noiseSessionCleared(let peerID):
            updateEncryptionStatus(for: peerID)

        case .bluetoothStateUpdated(let state):
            updateBluetoothState(state)
        }
    }

    @MainActor
    func didReceiveTransportMessageSynchronously(_ message: BitchatMessage) -> Bool {
        transportEventCoordinator.didReceiveMessageSynchronously(message)
    }

    // MARK: - QR Verification API
    @MainActor
    func beginQRVerification(with qr: VerificationService.VerificationQR) -> Bool {
        verificationCoordinator.beginQRVerification(with: qr)
    }

    @MainActor
    func cleanupOldReadReceipts() {
        deliveryCoordinator.cleanupOldReadReceipts()
        auditConversationStore()
    }

    /// Periodic on-device verification of the `ConversationStore`'s
    /// correctness invariants, piggybacked on the read-receipt cleanup
    /// cadence (peer-list updates) so no extra timer exists. Loud on
    /// violation (one error line each), near-silent when healthy (sampled
    /// heartbeat: first + every Nth audit). The audit is O(total messages)
    /// and allocation-free while healthy — measured ~0.5 ms at 5k messages
    /// (see `PerformanceBaselineTests.testConversationStoreAudit`), cheap
    /// relative to its cadence, so it always runs.
    @MainActor
    private func auditConversationStore() {
        let appendCount = conversations.appendCount
        let totalMessages = conversations.totalMessageCount
        let conversationCount = conversations.conversationsByID.count
        // Skip redundant O(total messages) full scan on idle peer-list updates
        // when the store has not mutated since the previous clean audit.
        if storeAuditCount > 0,
           appendCount == storeAuditLastAppendCount,
           totalMessages == storeAuditLastTotalMessageCount,
           conversationCount == storeAuditLastConversationCount {
            return
        }

        storeAuditCount += 1
        let violations = conversations.auditInvariants()
        guard violations.isEmpty else {
            for violation in violations {
                SecureLogger.error("🚨 ConversationStore invariant violated: \(violation)", category: .session)
            }
            return
        }
        if storeAuditCount == 1 || storeAuditCount.isMultiple(of: TransportConfig.conversationStoreAuditLogInterval) {
            SecureLogger.debug(
                "Store audit OK: \(conversationCount) conversations, \(totalMessages) messages, map=\(conversations.messageIDMapCount), appends since last audit=\(appendCount - storeAuditLastAppendCount)",
                category: .session
            )
        }
        storeAuditLastAppendCount = appendCount
        storeAuditLastTotalMessageCount = totalMessages
        storeAuditLastConversationCount = conversationCount
    }

    func parseMentions(from content: String) -> [String] {
        composerCoordinator.parseMentions(from: content)
    }

    // MARK: - Delivery Tracking

    func didUpdateMessageDeliveryStatus(_ messageID: String, status: DeliveryStatus) {
        performDeliveryUpdate { coordinator in
            coordinator.didUpdateMessageDeliveryStatus(messageID, status: status)
        }
    }

    func updateMessageDeliveryStatus(_ messageID: String, status: DeliveryStatus) {
        performDeliveryUpdate { coordinator in
            coordinator.updateMessageDeliveryStatus(messageID, status: status)
        }
    }

    // MARK: - Helper for System Messages
    func addSystemMessage(_ content: String, timestamp: Date = Date()) {
        publicConversationCoordinator.addSystemMessage(content, timestamp: timestamp)
    }

    /// Add a system message to the mesh timeline only (never geohash).
    /// If mesh is currently active, also append to the visible `messages`.
    @MainActor
    func addMeshOnlySystemMessage(_ content: String) {
        publicConversationCoordinator.addMeshOnlySystemMessage(content)
    }

    /// Public helper to add a system message to the public chat timeline.
    /// Also persists the message into the active channel's backing store so it survives timeline rebinds.
    @MainActor
    func addPublicSystemMessage(_ content: String) {
        publicConversationCoordinator.addPublicSystemMessage(content)
    }

    /// Add a local system message to one specific geohash timeline, active or
    /// not. Used by the board's new-pin alerts to scope-match the pin's channel.
    @MainActor
    func addGeohashSystemMessage(_ content: String, geohash: String) {
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(),
            isRelay: false
        )
        appendGeohashMessageIfAbsent(systemMessage, toGeohash: geohash)
    }
    // Send a public message without adding a local user echo.
    // Used for emotes where we want a local system-style confirmation instead.
    @MainActor
    func sendPublicRaw(_ content: String) {
        publicConversationCoordinator.sendPublicRaw(content)
    }

    // Send a normal public message (with local echo) to the active channel.
    // CommandContextProvider hook for commands that post real messages
    // (`/pay`); only called when no private chat is selected.
    @MainActor
    func sendPublicMessage(_ content: String) {
        sendMessage(content)
    }

    /// Handle incoming public message. Returns `true` when the message was
    /// accepted into the timeline (not blocked, duplicate, rate-limited, or
    /// absorbed into an existing live-voice burst).
    @MainActor
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool {
        handlePublicMessage(message, radioCopyTag: nil)
    }

    /// `handlePublicMessage(_:)` for a message the mesh transport delivered
    /// together with the radio-copy tag of its packet. The tag goes to the
    /// bridge and nowhere else: the message is stored, so it does not carry
    /// the tag.
    @MainActor
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage, radioCopyTag: String?) -> Bool {
        // Bridge hints are unauthenticated and may never suppress a genuine
        // BLE sender. Once the radio packet has passed BLE signature checks,
        // replace any earlier bridge alias before this row is enqueued.
        if !message.isBridged,
           let senderPeerID = message.senderPeerID,
           !senderPeerID.isGeoChat {
            BridgeService.shared.handleAuthenticatedRadioMessage(
                messageID: message.id,
                radioCopyTag: radioCopyTag
            )
        }
        // A finalized voice note whose burst already streamed in live swaps
        // into the existing bubble instead of appearing twice.
        if liveVoiceCoordinator.absorbFinalizedVoiceNote(message) { return false }
        return publicConversationCoordinator.handlePublicMessage(message)
    }

    /// Check for mentions and send notifications
    func checkForMentions(_ message: BitchatMessage) {
        publicConversationCoordinator.checkForMentions(message)
    }

    /// Send haptic feedback for special messages (iOS only)
    func sendHapticFeedback(for message: BitchatMessage) {
        publicConversationCoordinator.sendHapticFeedback(for: message)
}

}

@MainActor
extension ChatViewModel {
    func enqueueLegacyPrivateMediaConsent(
        for peerID: PeerID,
        transferId: String,
        messageID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let request = LegacyPrivateMediaConsentRequest(
            id: UUID(),
            peerID: peerID,
            peerName: nicknameForPeer(peerID),
            transferId: transferId,
            messageID: messageID
        )
        pendingLegacyPrivateMediaConsents.append(PendingLegacyPrivateMediaConsent(
            request: request,
            completion: completion
        ))
        if legacyPrivateMediaConsentRequest == nil {
            legacyPrivateMediaConsentRequest = request
        }
    }

    func resolveLegacyPrivateMediaConsent(requestID: UUID, approved: Bool) {
        // SwiftUI may report both the selected button and the presentation
        // binding's dismissal. Resolve only the exact request that was shown;
        // a duplicate callback for it must not consume the next queued send.
        guard legacyPrivateMediaConsentRequest?.id == requestID,
              pendingLegacyPrivateMediaConsents.first?.request.id == requestID else {
            return
        }
        let resolved = pendingLegacyPrivateMediaConsents.removeFirst()
        // Drive the boolean presentation state through false before showing
        // the next queued per-send warning. Otherwise SwiftUI sees true→true,
        // closes the first dialog, and never presents the second.
        legacyPrivateMediaConsentRequest = nil
        resolved.completion(approved)
        presentNextLegacyPrivateMediaConsentDeferred()
    }

    func invalidateLegacyPrivateMediaConsent(transferId: String, messageID: String) {
        let invalidatedIDs = Set(
            pendingLegacyPrivateMediaConsents.compactMap { pending -> UUID? in
                let request = pending.request
                return request.transferId == transferId && request.messageID == messageID
                    ? request.id
                    : nil
            }
        )
        guard !invalidatedIDs.isEmpty else { return }

        pendingLegacyPrivateMediaConsents.removeAll {
            invalidatedIDs.contains($0.request.id)
        }
        if let currentID = legacyPrivateMediaConsentRequest?.id,
           invalidatedIDs.contains(currentID) {
            legacyPrivateMediaConsentRequest = nil
            presentNextLegacyPrivateMediaConsentDeferred()
        }
    }

    func cancelAllLegacyPrivateMediaConsents() {
        let pending = pendingLegacyPrivateMediaConsents
        pendingLegacyPrivateMediaConsents.removeAll()
        legacyPrivateMediaConsentRequest = nil
        for item in pending {
            item.completion(false)
        }
    }

    private func presentNextLegacyPrivateMediaConsentDeferred() {
        guard legacyPrivateMediaConsentRequest == nil,
              let nextRequestID = pendingLegacyPrivateMediaConsents.first?.request.id else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.legacyPrivateMediaConsentRequest == nil,
                  self.pendingLegacyPrivateMediaConsents.first?.request.id == nextRequestID else {
                return
            }
            self.legacyPrivateMediaConsentRequest = self.pendingLegacyPrivateMediaConsents[0].request
        }
    }
}
// End of ChatViewModel class
