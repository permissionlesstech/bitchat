import BitFoundation
import BitLogger
import Foundation

/// In-memory relationship changes have different delivery rules from
/// private messages. Keep only the latest toggle per peer and sender.
@MainActor
final class FavoriteNotificationQueue {
    private let routes: MessageRoutes
    var isRecipientBlocked: ((PeerID, String?) -> Bool)?
    /// Reports whether a notification that Nostr can carry still waits.
    var onPendingNostrChange: ((Bool) -> Void)?
    /// A relay publish failed and the entry stays queued.
    var onPublishFailed: (() -> Void)?

    init(routes: MessageRoutes) {
        self.routes = routes
    }

    private enum Handoff {
        case delivered
        /// A Nostr publish for this peer has no relay answer yet.
        case awaitingRelay
        case noRoute
    }

    private struct PendingFavoriteNotification {
        /// The same ID on every retry, so the recipient can ignore a second copy.
        let messageID: String
        let isFavorite: Bool
        let cachedNostrNpub: String?
        let senderNostrPubkeyHex: String?
        let customFavoritePayload: String?
        var failedPublishes = 0
    }

    private static let maxFailedPublishes = 8

    /// Latest desired `[FAVORITED]` / `[UNFAVORITED]` notification for a peer
    /// that had no live BLE or Nostr route when toggled, or that no relay has
    /// accepted yet; flushed automatically on BLE reconnect or DM relay
    /// reconnect. Captures any known Nostr npub
    /// so unfavoriting a one-sided favorite (which immediately deletes the
    /// persisted record) still delivers `[UNFAVORITED]` once relays reconnect.
    private var pending: [PeerID: PendingFavoriteNotification] = [:] {
        didSet { onPendingNostrChange?(pending.values.contains { $0.cachedNostrNpub != nil }) }
    }

    /// Message ID of the one Nostr publish in flight, by short peer ID. A newer
    /// toggle waits for it, so relays get the toggles in order.
    private var publishing: [PeerID: String] = [:]

    func cancel(for peerID: PeerID) {
        clearPendingFavoriteNotification(for: peerID)
    }

    func removeAll() {
        publishing.removeAll()
        pending.removeAll()
    }

    func send(
        to peerID: PeerID,
        isFavorite: Bool,
        recipientNpubHint: String? = nil,
        customFavoritePayload: String? = nil
    ) {
        let currentSenderPubkeyHex = routes.nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        let normalizedHintNpub = FavoritesPersistenceService.normalizeNostrNpub(recipientNpubHint)
        let liveNpub = routes.nostrTransport?.favoriteNotificationNpub(for: peerID) ?? normalizedHintNpub
        if isRecipientBlocked?(peerID, liveNpub) == true {
            clearPendingFavoriteNotification(for: peerID)
            return
        }
        let preserved = peekPreservedMetadata(for: peerID, expectedSenderPubkeyHex: currentSenderPubkeyHex)
        let effectiveCustomPayload = isFavorite ? (customFavoritePayload ?? preserved.customFavoritePayload) : nil
        let messageID = UUID().uuidString
        let handoff = deliverFavoriteNotificationIfLive(
            to: peerID,
            messageID: messageID,
            isFavorite: isFavorite,
            cachedNostrNpub: normalizedHintNpub ?? preserved.npub,
            expectedSenderPubkeyHex: currentSenderPubkeyHex,
            customFavoritePayload: effectiveCustomPayload
        )
        if handoff == .delivered {
            clearPendingFavoriteNotification(for: peerID)
            return
        }
        // No live BLE path and no relay OK yet: retain the latest toggle
        // (along with any snapshotted Nostr npub and signed invite-acceptance
        // bundle) so mutual-favorite sync finishes automatically on reconnect
        // instead of silently leaving the relationship stuck one-sided.
        let cachedNostrNpub = liveNpub ?? preserved.npub
        if isRecipientBlocked?(peerID, cachedNostrNpub) == true {
            clearPendingFavoriteNotification(for: peerID)
            return
        }
        // Replace in one assignment. An empty queue in between would release
        // the network hold.
        var updated = pendingWithout(peerID)
        updated[peerID] = PendingFavoriteNotification(
            messageID: messageID,
            isFavorite: isFavorite,
            cachedNostrNpub: cachedNostrNpub,
            senderNostrPubkeyHex: currentSenderPubkeyHex,
            customFavoritePayload: effectiveCustomPayload
        )
        pending = updated
        SecureLogger.debug("Queued FAVORITE(\(isFavorite)) for \(peerID.id.prefix(8))… until \(handoff == .awaitingRelay ? "relay OK" : "reconnect")", category: .routing)
    }

    private func deliverFavoriteNotificationIfLive(
        to peerID: PeerID,
        messageID: String,
        isFavorite: Bool,
        cachedNostrNpub: String? = nil,
        expectedSenderPubkeyHex: String? = nil,
        customFavoritePayload: String? = nil
    ) -> Handoff {
        if isRecipientBlocked?(peerID, cachedNostrNpub) == true {
            return .noRoute
        }
        if let transport = routes.connectedTransport(for: peerID) {
            transport.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
            return .delivered
        }
        if let transport = routes.transports.first(where: {
            $0 !== routes.nostrTransport && $0.isPeerReachable(peerID) && $0.canDeliverPromptly(to: peerID)
        }) {
            transport.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
            return .delivered
        }
        if (routes.isNostrDeliveryAllowed?() ?? true), let nostr = routes.nostrTransport, nostr.hasConnectedDMRelay {
            let canSendLive = nostr.canSendFavoriteNotification(to: peerID)
            let liveNpub = nostr.favoriteNotificationNpub(for: peerID)
            let fallbackNpub = FavoritesPersistenceService.normalizeNostrNpub(cachedNostrNpub)
            let resolvedNpub = liveNpub ?? fallbackNpub
            if isRecipientBlocked?(peerID, resolvedNpub) == true {
                return .noRoute
            }
            if let fallbackNpub, fallbackNpub != resolvedNpub,
               isRecipientBlocked?(peerID, fallbackNpub) == true {
                return .noRoute
            }
            if canSendLive || liveNpub != nil || fallbackNpub != nil {
                let short = peerID.toShort()
                guard publishing[short] == nil else { return .awaitingRelay }
                publishing[short] = messageID
                // One-sided relationships aren't Nostr-reachable for normal DMs,
                // but still need [FAVORITED]/[UNFAVORITED] routed over Nostr.
                nostr.sendFavoriteNotification(
                    to: peerID,
                    isFavorite: isFavorite,
                    recipientNpubOverride: canSendLive ? nil : resolvedNpub,
                    expectedSenderPubkeyHex: expectedSenderPubkeyHex,
                    customFavoritePayload: isFavorite ? customFavoritePayload : nil,
                    messageID: messageID
                ) { [weak self] accepted in
                    self?.finishNostrPublish(messageID: messageID, for: short, accepted: accepted)
                }
                return .awaitingRelay
            }
        }
        return .noRoute
    }

    private func finishNostrPublish(messageID: String, for short: PeerID, accepted: Bool) {
        guard publishing[short] == messageID else { return }
        publishing[short] = nil
        guard let key = pending.first(where: { $0.value.messageID == messageID })?.key,
              var entry = pending[key] else {
            // The entry is gone. Send the newer toggle, if one waits.
            flush(for: short)
            return
        }
        if accepted {
            pending[key] = nil
            return
        }
        entry.failedPublishes += 1
        guard entry.failedPublishes < Self.maxFailedPublishes else {
            pending[key] = nil
            SecureLogger.warning("Dropped FAVORITE(\(entry.isFavorite)) for \(short.id.prefix(8))… after \(entry.failedPublishes) failed publishes", category: .routing)
            return
        }
        pending[key] = entry
        onPublishFailed?()
    }

    private func peekPreservedMetadata(
        for peerID: PeerID,
        expectedSenderPubkeyHex: String?
    ) -> (npub: String?, customFavoritePayload: String?) {
        let short = peerID.toShort()
        if let existing = pending[peerID],
           existing.senderNostrPubkeyHex == expectedSenderPubkeyHex {
            return (existing.cachedNostrNpub, existing.isFavorite ? existing.customFavoritePayload : nil)
        }
        for (key, existing) in pending where (key == peerID || key.toShort() == short) && existing.senderNostrPubkeyHex == expectedSenderPubkeyHex {
            return (existing.cachedNostrNpub, existing.isFavorite ? existing.customFavoritePayload : nil)
        }
        return (nil, nil)
    }

    private func pendingWithout(_ peerID: PeerID) -> [PeerID: PendingFavoriteNotification] {
        let short = peerID.toShort()
        return pending.filter { key, _ in key != peerID && key.toShort() != short }
    }

    private func clearPendingFavoriteNotification(for peerID: PeerID) {
        pending = pendingWithout(peerID)
    }

    func flush(for peerID: PeerID? = nil) {
        guard !pending.isEmpty else { return }
        let currentSenderPubkeyHex = routes.nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        let targetShort = peerID?.toShort()
        let candidates = pending.filter { key, _ in
            guard let peerID, let targetShort else { return true }
            return key == peerID || key.toShort() == targetShort
        }
        for (storedPeerID, pending) in candidates {
            if let expectedSender = pending.senderNostrPubkeyHex,
               currentSenderPubkeyHex != expectedSender {
                if currentSenderPubkeyHex != nil {
                    clearPendingFavoriteNotification(for: storedPeerID)
                    SecureLogger.warning("Dropped queued FAVORITE(\(pending.isFavorite)) for \(storedPeerID.id.prefix(8))… after identity change", category: .routing)
                }
                continue
            }
            let liveNpub = (peerID.flatMap { routes.nostrTransport?.favoriteNotificationNpub(for: $0) })
                ?? routes.nostrTransport?.favoriteNotificationNpub(for: storedPeerID)
            let candidateNpubs = [liveNpub, pending.cachedNostrNpub].compactMap { $0 }
            let isBlocked: Bool = {
                if isRecipientBlocked?(storedPeerID, liveNpub ?? pending.cachedNostrNpub) == true {
                    return true
                }
                if let peerID, isRecipientBlocked?(peerID, liveNpub ?? pending.cachedNostrNpub) == true {
                    return true
                }
                for npub in candidateNpubs {
                    if isRecipientBlocked?(storedPeerID, npub) == true {
                        return true
                    }
                    if let peerID, isRecipientBlocked?(peerID, npub) == true {
                        return true
                    }
                }
                return false
            }()
            if isBlocked {
                clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Dropped queued FAVORITE(\(pending.isFavorite)) for blocked peer \(storedPeerID.id.prefix(8))…", category: .routing)
                continue
            }
            let recipients = peerID.map { [$0, storedPeerID] } ?? [storedPeerID]
            for recipient in recipients {
                let handoff = deliverFavoriteNotificationIfLive(
                    to: recipient,
                    messageID: pending.messageID,
                    isFavorite: pending.isFavorite,
                    cachedNostrNpub: pending.cachedNostrNpub,
                    expectedSenderPubkeyHex: pending.senderNostrPubkeyHex,
                    customFavoritePayload: pending.isFavorite ? pending.customFavoritePayload : nil
                )
                if handoff == .noRoute { continue }
                if handoff == .delivered {
                    clearPendingFavoriteNotification(for: storedPeerID)
                    SecureLogger.debug("Flushed queued FAVORITE(\(pending.isFavorite)) for \(storedPeerID.id.prefix(8))…", category: .routing)
                }
                break
            }
        }
    }
}
