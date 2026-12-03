//
// PrivateChatManager.swift
// bitchat
//
// Manages private chat sessions and messages
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import BitFoundation
import Foundation

/// Manages private chat session policy (selection delegation, unread clearing,
/// consolidation). Message and selection state live in the single-writer
/// `ConversationStore`; read-receipt tracking and sending live exclusively in
/// `ChatViewModel` / `ChatLifecycleCoordinator`.
@MainActor
final class PrivateChatManager {
    /// Current direct-conversation selection, read directly from `ConversationStore`.
    var selectedPeer: PeerID? {
        conversationStore?.selectedPrivatePeerID
    }

    weak var meshService: Transport?
    // Peer service for looking up peer info during consolidation
    weak var unifiedPeerService: UnifiedPeerService?
    /// Single source of truth for message and selection state; injected by
    /// the bootstrapper (`wireServiceGraph`).
    var conversationStore: ConversationStore?
    /// Optional fallback resolver for mapping an offline 16-hex short peer ID
    /// to its 64-hex Noise-key `PeerID` when `unifiedPeerService` doesn't have
    /// a live mesh snapshot.
    var resolveStablePeerID: ((PeerID) -> PeerID?)?
    /// Optional hook to reconcile disappearing-message timers when folding an
    /// authenticated alias conversation into the target peer ID.
    var migrateDisappearingTimer: ((_ from: PeerID, _ to: PeerID) -> Void)?

    init(meshService: Transport? = nil, conversationStore: ConversationStore? = nil) {
        self.meshService = meshService
        self.conversationStore = conversationStore
    }

    #if DEBUG
    // MARK: - Derived message state (read-only compat views)

    /// All private chats keyed by routing peer ID, derived from the store.
    /// Mutations go through the store's intent API only.
    @MainActor
    var privateChats: [PeerID: [BitchatMessage]] {
        conversationStore?.directMessagesByRoutingPeerID() ?? [:]
    }

    /// Unread chats, derived from the store's unread state.
    @MainActor
    var unreadMessages: Set<PeerID> {
        conversationStore?.unreadDirectRoutingPeerIDs() ?? []
    }
    #endif

    @MainActor
    private func messages(for peerID: PeerID) -> [BitchatMessage] {
        conversationStore?.conversationsByID[.directPeer(peerID)]?.messages ?? []
    }

    // MARK: - Message Consolidation

    /// Consolidates history across authenticated short-ID (16-hex) and
    /// stable Noise-key (64-hex) aliases into `peerID`'s chat in both
    /// directions (e.g., BLE 16-hex → Nostr 64-hex when a peer moves out of
    /// radio range, and Nostr 64-hex → BLE 16-hex when they come back).
    /// - Parameters:
    ///   - peerID: The target peer ID to consolidate messages into
    ///   - persistedReadReceipts: The persisted read receipts set from ChatViewModel (UserDefaults-backed)
    /// - Returns: True if any unread messages were found during consolidation
    @MainActor
    func consolidateMessages(for peerID: PeerID, persistedReadReceipts: Set<String>) -> Bool {
        guard let meshService = meshService,
              let store = conversationStore,
              !peerID.isEmpty,
              peerID.prefix == .empty,
              !peerID.isGroup,
              !peerID.isGeoDM,
              !peerID.isGeoChat else {
            return false
        }

        var sourcePeerIDs: [PeerID] = []
        if peerID.noiseKey != nil {
            let shortPeerID = peerID.toShort()
            if shortPeerID != peerID {
                sourcePeerIDs.append(shortPeerID)
            }
        } else if peerID.isShort {
            if let peer = unifiedPeerService?.getPeer(by: peerID),
               peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                let noiseKeyHex = PeerID(hexData: peer.noisePublicKey)
                if noiseKeyHex != peerID {
                    sourcePeerIDs.append(noiseKeyHex)
                }
            } else if let stablePeerID = resolveStablePeerID?(peerID),
                      stablePeerID.isNoiseKeyHex,
                      stablePeerID != peerID {
                sourcePeerIDs.append(stablePeerID)
            }
        }

        guard !sourcePeerIDs.isEmpty else { return false }

        var hasUnreadMessages = false
        for sourcePeerID in sourcePeerIDs {
            let sourceWasUnread = store.unreadConversations.contains(.directPeer(sourcePeerID))
            let aliasMessages = messages(for: sourcePeerID)
            guard !aliasMessages.isEmpty else {
                // Still migrate any disappearing timer (e.g. `.ephemeral` RAM-only or
                // expired `.hours24` chat) so privacy settings are never dropped on alias switch.
                migrateDisappearingTimer?(sourcePeerID, peerID)
                if sourceWasUnread {
                    hasUnreadMessages = true
                    store.markUnread(.directPeer(peerID))
                }
                store.markRead(.directPeer(sourcePeerID))
                continue
            }

            var sourceHasUnread = sourceWasUnread
            for message in aliasMessages {
                // Rewrite the peer's senderPeerID to the target routing key so
                // read receipts and message grouping stay consistent across
                // BLE ↔ Nostr transitions while keeping our own rows ours.
                let updatedMessage = BitchatMessage(
                    id: message.id,
                    sender: message.sender,
                    content: message.content,
                    timestamp: message.timestamp,
                    isRelay: message.isRelay,
                    originalSender: message.originalSender,
                    isPrivate: message.isPrivate,
                    recipientNickname: message.recipientNickname,
                    senderPeerID: message.senderPeerID == meshService.myPeerID ? meshService.myPeerID : peerID,
                    mentions: message.mentions,
                    deliveryStatus: message.deliveryStatus,
                    isBridged: message.isBridged
                )
                // Store append dedups by message ID (skips ones the
                // target chat already has).
                guard store.append(updatedMessage, to: .directPeer(peerID)) else { continue }

                // Check for recent unread messages (< 60s, not sent by us, not already read)
                // Use persistedReadReceipts to correctly identify already-read messages after app restart
                if message.senderPeerID != meshService.myPeerID {
                    let messageAge = Date().timeIntervalSince(message.timestamp)
                    if messageAge < 60 && !persistedReadReceipts.contains(message.id) {
                        sourceHasUnread = true
                    }
                }
            }

            if sourceHasUnread {
                hasUnreadMessages = true
            }

            // Migrate disappearing timer AFTER appending alias messages so expiration
            // pruning and next-sweep scheduling cover the merged timeline.
            migrateDisappearingTimer?(sourcePeerID, peerID)

            if sourceHasUnread {
                store.markUnread(.directPeer(peerID))
            } else {
                store.markRead(.directPeer(sourcePeerID))
            }

            store.removeConversation(.directPeer(sourcePeerID))
        }

        return hasUnreadMessages
    }

    /// Start a private chat with a peer. Selection and unread clearing mutate
    /// through the store's intent API; outbound read-receipt routing is owned
    /// solely by `ChatLifecycleCoordinator.markPrivateMessagesAsRead(from:)`.
    @MainActor
    func startChat(with peerID: PeerID) {
        // Also creates the conversation if needed and updates the derived
        // `selectedConversationID`; `selectedPeer` mirrors the change.
        conversationStore?.setSelectedPrivatePeer(peerID)
        markAsRead(from: peerID)
    }

    /// End the current private chat (selection returns to the active public
    /// channel's conversation).
    func endChat() {
        conversationStore?.setSelectedPrivatePeer(nil)
    }

    /// Clears the unread indicator for a peer's direct conversation.
    /// Read-receipt transmission is owned exclusively by `ChatLifecycleCoordinator`
    /// so there is a single source of truth for sent receipts and privacy gates.
    @MainActor
    func markAsRead(from peerID: PeerID) {
        conversationStore?.markRead(.directPeer(peerID))
    }
}
