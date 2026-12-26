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
    /// Optional resolver for an authenticated account-DM Nostr alias
    /// (`nostr_<16hex>`) bound to `peerID`. Must return `nil` for location
    /// GeoDMs and unverified or colliding keys so geohash threads stay isolated.
    var resolveAccountNostrPeerID: ((PeerID) -> PeerID?)?
    /// Optional hook to reconcile disappearing-message timers when folding an
    /// authenticated alias conversation into the target peer ID.
    var migrateDisappearingTimer: ((_ from: PeerID, _ to: PeerID) -> Void)?
    /// Keeps handled reads handled when an alias thread with another READ
    /// scope (an account Nostr alias) folds into the target thread.
    var carryReadRecords: ((_ from: PeerID, _ to: PeerID) -> Void)?

    /// Runs after a chat is opened, switched or closed.
    var onSelectionChanged: (() -> Void)?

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
        let isAllowedPrefix = peerID.prefix == .empty
            || (peerID.prefix == .noise && peerID.isNoiseKeyHex)
        guard meshService != nil,
              let store = conversationStore,
              !peerID.isEmpty,
              isAllowedPrefix,
              !peerID.isGroup,
              !peerID.isGeoDM,
              !peerID.isGeoChat else {
            return false
        }

        var sourcePeerIDs: [PeerID] = []
        if let noiseKey = peerID.noiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let unprefixedPeerID = PeerID(hexData: noiseKey)
            if unprefixedPeerID != peerID {
                sourcePeerIDs.append(unprefixedPeerID)
            }
            let shortPeerID = unprefixedPeerID.toShort()
            if shortPeerID != peerID, !sourcePeerIDs.contains(shortPeerID) {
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

        if let nostrPeerID = resolveAccountNostrPeerID?(peerID),
           nostrPeerID.isGeoDM,
           nostrPeerID != peerID,
           !sourcePeerIDs.contains(nostrPeerID) {
            sourcePeerIDs.append(nostrPeerID)
        }

        guard !sourcePeerIDs.isEmpty else { return false }

        var hasUnreadMessages = false
        for sourcePeerID in sourcePeerIDs {
            let sourceWasUnread = store.unreadConversations.contains(.directPeer(sourcePeerID))
            let aliasMessages = messages(for: sourcePeerID)
            let destination = ConversationID.directPeer(peerID)
            let current = store.conversationsByID[destination]
            let cutoff = Date().addingTimeInterval(-60)
            let hasNewIncoming = aliasMessages.contains { message in
                message.senderPeerID == sourcePeerID && message.timestamp > cutoff
                    && !persistedReadReceipts.contains(message.id)
                    && current?.message(withID: message.id) == nil
            }

            // Move selection and unread state together. Rewrite only the
            // authenticated peer's rows, preserving local/system authorship
            // and the destination's copy when both transports delivered it.
            store.migrateConversation(from: .directPeer(sourcePeerID), to: destination)
            if !aliasMessages.isEmpty {
                store.rewriteSenderPeerID(from: sourcePeerID, to: peerID, in: destination)
            }
            migrateDisappearingTimer?(sourcePeerID, peerID)
            carryReadRecords?(sourcePeerID, peerID)
            if hasNewIncoming || sourceWasUnread {
                hasUnreadMessages = true
                store.markUnread(destination)
            }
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
        onSelectionChanged?()
    }

    /// End the current private chat (selection returns to the active public
    /// channel's conversation).
    func endChat() {
        conversationStore?.setSelectedPrivatePeer(nil)
        onSelectionChanged?()
    }

    /// Clears the unread indicator for a peer's direct conversation.
    /// Read-receipt transmission is owned exclusively by `ChatLifecycleCoordinator`
    /// so there is a single source of truth for sent receipts and privacy gates.
    @MainActor
    func markAsRead(from peerID: PeerID) {
        conversationStore?.markRead(.directPeer(peerID))
    }
}
