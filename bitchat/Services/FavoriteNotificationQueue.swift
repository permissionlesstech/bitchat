import BitFoundation
import BitLogger
import Foundation

/// In-memory relationship changes have different delivery rules from
/// private messages. Keep only the latest toggle per peer and sender.
@MainActor
final class FavoriteNotificationQueue {
    private let routes: MessageRoutes
    var isRecipientBlocked: ((PeerID, String?) -> Bool)?

    init(routes: MessageRoutes) {
        self.routes = routes
    }

    private struct PendingFavoriteNotification {
        let isFavorite: Bool
        let cachedNostrNpub: String?
        let senderNostrPubkeyHex: String?
        let customFavoritePayload: String?
    }

    /// Latest desired `[FAVORITED]` / `[UNFAVORITED]` notification for a peer
    /// that had no live BLE or Nostr route when toggled; flushed automatically
    /// on BLE reconnect or DM relay reconnect. Captures any known Nostr npub
    /// so unfavoriting a one-sided favorite (which immediately deletes the
    /// persisted record) still delivers `[UNFAVORITED]` once relays reconnect.
    private var pending: [PeerID: PendingFavoriteNotification] = [:]

    func cancel(for peerID: PeerID) {
        _ = clearPendingFavoriteNotification(for: peerID)
    }

    func removeAll() {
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
            _ = clearPendingFavoriteNotification(for: peerID)
            return
        }
        let preserved = peekPreservedMetadata(for: peerID, expectedSenderPubkeyHex: currentSenderPubkeyHex)
        let effectiveCustomPayload = isFavorite ? (customFavoritePayload ?? preserved.customFavoritePayload) : nil
        if deliverFavoriteNotificationIfLive(
            to: peerID,
            isFavorite: isFavorite,
            cachedNostrNpub: normalizedHintNpub ?? preserved.npub,
            expectedSenderPubkeyHex: currentSenderPubkeyHex,
            customFavoritePayload: effectiveCustomPayload
        ) {
            _ = clearPendingFavoriteNotification(for: peerID)
            return
        }
        // No live BLE or Nostr relay path right now: retain the latest toggle
        // (along with any snapshotted Nostr npub and signed invite-acceptance
        // bundle) so mutual-favorite sync finishes automatically on reconnect
        // instead of silently leaving the relationship stuck one-sided.
        let cleared = clearPendingFavoriteNotification(
            for: peerID,
            preservingNpubForSender: currentSenderPubkeyHex
        )
        let cachedNostrNpub = liveNpub ?? cleared.npub
        if isRecipientBlocked?(peerID, cachedNostrNpub) == true {
            return
        }
        pending[peerID] = PendingFavoriteNotification(
            isFavorite: isFavorite,
            cachedNostrNpub: cachedNostrNpub,
            senderNostrPubkeyHex: currentSenderPubkeyHex,
            customFavoritePayload: isFavorite ? (customFavoritePayload ?? cleared.customFavoritePayload) : nil
        )
        SecureLogger.debug("Queued FAVORITE(\(isFavorite)) for \(peerID.id.prefix(8))… until reconnect", category: .routing)
    }

    private func deliverFavoriteNotificationIfLive(
        to peerID: PeerID,
        isFavorite: Bool,
        cachedNostrNpub: String? = nil,
        expectedSenderPubkeyHex: String? = nil,
        customFavoritePayload: String? = nil
    ) -> Bool {
        if isRecipientBlocked?(peerID, cachedNostrNpub) == true {
            return false
        }
        if let transport = routes.connectedTransport(for: peerID) {
            transport.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
            return true
        }
        if let transport = routes.transports.first(where: {
            $0 !== routes.nostrTransport && $0.isPeerReachable(peerID) && $0.canDeliverPromptly(to: peerID)
        }) {
            transport.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
            return true
        }
        if (routes.isNostrDeliveryAllowed?() ?? true), let nostr = routes.nostrTransport, nostr.hasConnectedDMRelay {
            let canSendLive = nostr.canSendFavoriteNotification(to: peerID)
            let liveNpub = nostr.favoriteNotificationNpub(for: peerID)
            let fallbackNpub = FavoritesPersistenceService.normalizeNostrNpub(cachedNostrNpub)
            let resolvedNpub = liveNpub ?? fallbackNpub
            if isRecipientBlocked?(peerID, resolvedNpub) == true {
                return false
            }
            if let fallbackNpub, fallbackNpub != resolvedNpub,
               isRecipientBlocked?(peerID, fallbackNpub) == true {
                return false
            }
            if canSendLive || liveNpub != nil || fallbackNpub != nil {
                // One-sided relationships aren't Nostr-reachable for normal DMs,
                // but still need [FAVORITED]/[UNFAVORITED] routed over Nostr.
                nostr.sendFavoriteNotification(
                    to: peerID,
                    isFavorite: isFavorite,
                    recipientNpubOverride: canSendLive ? nil : resolvedNpub,
                    expectedSenderPubkeyHex: expectedSenderPubkeyHex,
                    customFavoritePayload: isFavorite ? customFavoritePayload : nil
                )
                return true
            }
        }
        return false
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

    @discardableResult
    private func clearPendingFavoriteNotification(
        for peerID: PeerID,
        preservingNpubForSender expectedSenderPubkeyHex: String? = nil
    ) -> (npub: String?, customFavoritePayload: String?) {
        let short = peerID.toShort()
        var preservedNpub: String?
        var preservedCustomPayload: String?
        if let existing = pending[peerID],
           existing.senderNostrPubkeyHex == expectedSenderPubkeyHex {
            preservedNpub = existing.cachedNostrNpub
            if existing.isFavorite {
                preservedCustomPayload = existing.customFavoritePayload
            }
        }
        for key in Array(pending.keys) where key == peerID || key.toShort() == short {
            if let removed = pending.removeValue(forKey: key),
               removed.senderNostrPubkeyHex == expectedSenderPubkeyHex {
                if preservedNpub == nil {
                    preservedNpub = removed.cachedNostrNpub
                }
                if preservedCustomPayload == nil, removed.isFavorite {
                    preservedCustomPayload = removed.customFavoritePayload
                }
            }
        }
        return (preservedNpub, preservedCustomPayload)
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
                    _ = clearPendingFavoriteNotification(for: storedPeerID)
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
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Dropped queued FAVORITE(\(pending.isFavorite)) for blocked peer \(storedPeerID.id.prefix(8))…", category: .routing)
                continue
            }
            let recipients = peerID.map { [$0, storedPeerID] } ?? [storedPeerID]
            if recipients.contains(where: {
                deliverFavoriteNotificationIfLive(
                    to: $0,
                    isFavorite: pending.isFavorite,
                    cachedNostrNpub: pending.cachedNostrNpub,
                    expectedSenderPubkeyHex: pending.senderNostrPubkeyHex,
                    customFavoritePayload: pending.isFavorite ? pending.customFavoritePayload : nil
                )
            }) {
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Flushed queued FAVORITE(\(pending.isFavorite)) for \(storedPeerID.id.prefix(8))…", category: .routing)
            }
        }
    }
}

extension FavoriteNotificationQueue {
    /// Reconciles queued offline toggles after a same-identity backup restore:
    /// drops any entry from a different Nostr sender or whose desired state now
    /// contradicts the restored `FavoritesPersistenceService` snapshot.
    func reconcileWithCurrentFavorites(
        isFavoriteForNoiseKey: (Data) -> Bool,
        isFavoriteForShortPeerID: (PeerID) -> Bool
    ) {
        guard !pending.isEmpty else { return }
        let currentSender = routes.nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        for (storedPeerID, entry) in Array(pending) {
            if routes.nostrTransport != nil,
               let currentSender,
               entry.senderNostrPubkeyHex != currentSender {
                cancel(for: storedPeerID)
                continue
            }
            let isCurrentlyFavorite: Bool
            if let noiseKey = storedPeerID.noiseKey,
               noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                isCurrentlyFavorite = isFavoriteForNoiseKey(noiseKey)
            } else {
                isCurrentlyFavorite = isFavoriteForShortPeerID(storedPeerID.toShort())
            }
            if entry.isFavorite != isCurrentlyFavorite {
                cancel(for: storedPeerID)
            }
        }
    }
}
