//
// ChatPrivateConversationCoordinator+Inbound.swift
// bitchat
//

import BitFoundation
import BitLogger
import Foundation

extension ChatPrivateConversationCoordinator {
    /// Handles a standard NIP-17 / NIP-44 v2 plaintext DM from an external Nostr
    /// client (Damus, Amethyst, Primal, etc.) or a multi-device NIP-17 self-copy
    /// sent by another linked device sharing the same Nostr identity.
    /// `recipientPubkeyHex` is the local identity that received it.
    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        recipientPubkeyHex: String,
        messageTimestamp: Date,
        isSelfCopy: Bool,
        giftWrapID: String? = nil
    ) {
        guard let context else { return }
        if !isSelfCopy {
            if context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased())
                || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
                return
            }
        }

        guard markInboundGeoDMSeen(messageID, recipientPubkeyHex: recipientPubkeyHex) else { return }

        let accountPubkey = isSelfCopy ? context.nostrKeyMapping[convKey] : senderPubkey
        let conversationPeerID = consolidateAccountConversationAliases(for: convKey, accountPubkey: accountPubkey)
        if peerThreadsContainMessage(messageID, in: conversationPeerID, aliasesOf: convKey, accountPubkey: accountPubkey) {
            return
        }
        if context.isDeletedPrivateMessage(
            messageID: messageID,
            peerID: conversationPeerID,
            senderPubkey: senderPubkey,
            timestamp: messageTimestamp
        ) {
            return
        }

        if isSelfCopy {
            let peerPubkey = context.nostrKeyMapping[conversationPeerID]
                ?? context.nostrKeyMapping[convKey]
                ?? senderPubkey
            let peerNickname = resolvedNostrSender(
                senderPubkey: peerPubkey,
                convKey: conversationPeerID,
                isGeohashDM: false
            ).name
            let rawMessage = BitchatMessage(
                id: messageID,
                sender: context.nickname,
                content: content,
                timestamp: messageTimestamp,
                isRelay: false,
                isPrivate: true,
                recipientNickname: peerNickname,
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            )
            let message = processSelfCopyActionMessage(rawMessage, peerNickname: peerNickname)
            context.appendPrivateMessage(message, to: conversationPeerID)
            return
        }

        let resolvedSender = resolvedNostrSender(
            senderPubkey: senderPubkey,
            convKey: convKey,
            isGeohashDM: false
        )
        let senderName = resolvedSender.name
        let rawMessage = BitchatMessage(
            id: messageID,
            sender: senderName,
            content: content,
            timestamp: messageTimestamp,
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: conversationPeerID,
            deliveryStatus: .delivered(to: context.nickname, at: Date())
        )
        let message = resolvedSender.hasKnownNickname ? processActionMessage(rawMessage) : rawMessage

        let pushCandidateIDs = [messageID, giftWrapID].compactMap { $0 }
        if context.absorbFinalizedPrivateVoiceNote(message) {
            PushNotificationExtensionBridge.recordSeenEventIDs(pushCandidateIDs)
            return
        }

        context.appendPrivateMessage(message, to: conversationPeerID)
        PushNotificationExtensionBridge.recordSeenEventIDs(pushCandidateIDs)

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == conversationPeerID
        let wasReadBefore = context.hasHandledRead(messageID, in: conversationPeerID)
        let shouldMarkUnread = !wasReadBefore && !isViewing
        if shouldMarkUnread {
            context.markPrivateChatUnread(conversationPeerID, firstUnreadMessageID: message.id)
        }
        if !isViewing && shouldMarkUnread {
            let alreadyNotifiedByExtension = PushNotificationExtensionBridge.consumeDeliveredEventIDs(pushCandidateIDs)
            if !alreadyNotifiedByExtension {
                let isCatchUp = Date().timeIntervalSince(messageTimestamp) > TransportConfig.notificationCatchUpThresholdSeconds
                context.notifyPrivateMessage(
                    from: senderName,
                    message: message.content,
                    peerID: conversationPeerID,
                    isCatchUp: isCatchUp
                )
            }
        }
    }

    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isGeohashDM: Bool = false,
        giftWrapID: String? = nil
    ) {
        guard let context, let pm = PrivateMessagePacket.decode(from: payload.data) else { return }
        let messageId = pm.messageID

        // Block check before anything that answers the sender: a blocked
        // sender gets no DELIVERED or READ ack back (not even a liveness
        // signal) and doesn't consume a dedup slot. Check both the Nostr
        // blocklist and the Noise-identity blocklist (for known favorites).
        if context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased())
            || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
            return
        }

        let inboundKey = NostrInboundDMKey(messageID: messageId, recipientPubkeyHex: id.publicKeyHex)
        let isFirstSeen = markInboundGeoDMSeen(messageId, recipientPubkeyHex: id.publicKeyHex)
        if !isFirstSeen, !hasDeferredDeliveryAck(for: inboundKey), !context.hasPendingPushHandoffAck(messageId) {
            return
        }

        SecureLogger.info("GeoDM: recv PM <- sender=\(senderPubkey.prefix(8))… mid=\(messageId.prefix(8))…", category: .session)

        // Prefer the favorite's stored nickname when the sender resolved to a
        // known noise key; the Nostr display name is a geohash-scoped
        // fallback (e.g. "anon#678e") that would mislabel favorite-transport
        // DMs. Geohash conversations (nostr_ keys) keep the geo name.
        let resolvedSender = resolvedNostrSender(
            senderPubkey: senderPubkey,
            convKey: convKey,
            isGeohashDM: isGeohashDM
        )
        let senderName = resolvedSender.name

        // Favorite notifications ride the PM channel over account Nostr DMs;
        // never let geohash DMs mutate favorite or identity state, and never
        // emit a redundant kind-1059 DELIVERED ACK for favorite control frames.
        let trimmed = pm.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isGeohashDM, NotificationServiceProcessor.isFavoriteControlContent(trimmed) {
            guard isFirstSeen else { return }
            handleFavoriteNotification(
                trimmed,
                from: convKey,
                senderNickname: senderName,
                senderNostrPubkeyHex: senderPubkey,
                isGeohashDM: false
            )
            return
        }

        let conversationPeerID = consolidateAccountConversationAliases(for: convKey, accountPubkey: senderPubkey)

        if context.isDeletedPrivateMessage(
            messageID: messageId,
            peerID: conversationPeerID,
            senderPubkey: senderPubkey,
            timestamp: messageTimestamp
        ) {
            return
        }

        if peerThreadsContainMessage(messageId, in: conversationPeerID, aliasesOf: convKey, accountPubkey: senderPubkey) {
            // Only emit a DELIVERED ACK when this message was pre-inserted via
            // NSE push handoff (which could not send wire ACKs before relays
            // reconnected) or when an earlier gated delivery withheld its ACK;
            // skip redundant ACKs for already-persisted history or BLE-delivered
            // duplicates so reconnects never cause ACK push storms.
            if context.hasPendingPushHandoffAck(messageId) {
                if context.isNostrOutboundAllowed && context.isNostrRelayConnected {
                    if context.consumePendingPushHandoffAck(messageId) {
                        sendDeliveryAckIfNeeded(
                            to: messageId,
                            senderPubKey: senderPubkey,
                            from: id,
                            in: conversationPeerID,
                            messageTimestamp: messageTimestamp,
                            isGeohashDM: isGeohashDM
                        )
                    }
                } else {
                    queueDeferredDeliveryAck(
                        messageID: messageId,
                        senderPubKey: senderPubkey,
                        from: id,
                        in: conversationPeerID,
                        messageTimestamp: messageTimestamp,
                        isGeohashDM: isGeohashDM,
                        consumesPushHandoffAck: true
                    )
                }
            } else if hasDeferredDeliveryAck(for: inboundKey) {
                sendDeliveryAckIfNeeded(
                    to: messageId,
                    senderPubKey: senderPubkey,
                    from: id,
                    in: conversationPeerID,
                    messageTimestamp: messageTimestamp,
                    isGeohashDM: isGeohashDM
                )
            }
            // If this message was already inserted ahead of relay replay (e.g.
            // via the Notification Service Extension handoff on tap) while the
            // user is actively viewing the chat, still emit or withhold READ
            // now that the live relay delivery arrived.
            let isViewing = context.isAppActive && context.selectedPrivateChatPeer == conversationPeerID
            let aliases = Set(accountConversationAliases(for: convKey, accountPubkey: senderPubkey))
            if isViewing,
               context.networkActivationAllowed,
               !context.isOutgoingPrivateMessage(messageId, toAny: aliases),
               !context.hasHandledRead(messageId, in: conversationPeerID) {
                if context.sendReadReceiptsEnabled {
                    sendReadReceiptIfNeeded(to: messageId, senderPubKey: senderPubkey, from: id, in: conversationPeerID)
                } else {
                    context.markReadReceiptWithheld(messageId, in: conversationPeerID)
                }
            }
            return
        }

        guard isFirstSeen else { return }

        // Ack only once block, control, deletion, and duplicate checks pass.
        // Outbox retries of a message we've already acked are dropped by the
        // dedup guard, and markGeoDeliveryAckSent dedups sends per identity.
        sendDeliveryAckIfNeeded(
            to: messageId,
            senderPubKey: senderPubkey,
            from: id,
            in: conversationPeerID,
            messageTimestamp: messageTimestamp,
            isGeohashDM: isGeohashDM
        )

        let rawMessage = BitchatMessage(
            id: messageId,
            sender: senderName,
            content: pm.content,
            timestamp: messageTimestamp,
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: conversationPeerID,
            deliveryStatus: .delivered(to: context.nickname, at: Date())
        )
        let message = resolvedSender.hasKnownNickname ? processActionMessage(rawMessage) : rawMessage

        let pushCandidateIDs = [pm.messageID, giftWrapID].compactMap { $0 }
        if context.absorbFinalizedPrivateVoiceNote(message) {
            PushNotificationExtensionBridge.recordSeenEventIDs(pushCandidateIDs)
            return
        }

        context.appendPrivateMessage(message, to: conversationPeerID)
        PushNotificationExtensionBridge.recordSeenEventIDs(pushCandidateIDs)

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == conversationPeerID
        let wasReadBefore = context.hasHandledRead(messageId, in: conversationPeerID)
        let shouldMarkUnread = !wasReadBefore && !isViewing
        if shouldMarkUnread {
            context.markPrivateChatUnread(conversationPeerID, firstUnreadMessageID: message.id)
        }

        if isViewing, context.networkActivationAllowed {
            if context.sendReadReceiptsEnabled {
                sendReadReceiptIfNeeded(to: messageId, senderPubKey: senderPubkey, from: id, in: conversationPeerID)
            } else {
                // Receipts are off: record the read as handled, so turning
                // receipts on later never sends a READ for it after the fact.
                context.markReadReceiptWithheld(messageId, in: conversationPeerID)
            }
        }

        if !isViewing && shouldMarkUnread {
            let isReactionOff = MessageInteractionCodec.isReactionToggleOff(
                content: pm.content,
                matchingActor: { $0.senderPeerID != context.myPeerID && $0.sender != context.nickname },
                in: context.privateMessages(for: conversationPeerID)
            )
            if !isReactionOff && !PushNotificationExtensionBridge.consumeDeliveredEventIDs(pushCandidateIDs) {
                let isCatchUp = Date().timeIntervalSince(messageTimestamp) > TransportConfig.notificationCatchUpThresholdSeconds
                context.notifyPrivateMessage(
                    from: senderName,
                    message: message.content,
                    peerID: conversationPeerID,
                    isCatchUp: isCatchUp
                )
            }
        }

    }

    /// Immediately appends a BitChat (`bitchat1:`) DM that was already
    /// authenticated and decrypted on-device by `bitchatNotificationServiceExtension`,
    /// without consuming `markInboundGeoDMSeen` or dropping delivery/read ACKs
    /// while Nostr relays are still reconnecting. When relays later replay the
    /// same gift wrap, `handlePrivateMessage` sends the live `DELIVERED` ACK and
    /// deduplicates cleanly via `peerThreadsContainMessage`.
    @discardableResult
    func ingestPushDecryptedBitChatMessage(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        messageTimestamp: Date
    ) -> (conversationPeerID: PeerID, didInsert: Bool) {
        // Same rule as `PrivateMessagePacket.decode`, which this path skips:
        // a sender cannot choose a private-media message ID.
        guard let context, !PrivateMediaMessageIdentity.isStableID(messageID) else {
            return (convKey, false)
        }
        let normalizedSender = senderPubkey.lowercased()
        if context.isNostrBlocked(pubkeyHexLowercased: normalizedSender)
            || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
            return (convKey, false)
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !NotificationServiceProcessor.isFavoriteControlContent(trimmed),
              !trimmed.hasPrefix("verify:") else {
            return (convKey, false)
        }

        let conversationPeerID = consolidateAccountConversationAliases(for: convKey, accountPubkey: normalizedSender)
        if peerThreadsContainMessage(messageID, in: conversationPeerID, aliasesOf: convKey, accountPubkey: normalizedSender) {
            return (conversationPeerID, false)
        }
        if context.isDeletedPrivateMessage(
            messageID: messageID,
            peerID: conversationPeerID,
            senderPubkey: normalizedSender,
            timestamp: messageTimestamp
        ) {
            return (conversationPeerID, false)
        }

        let resolvedSender = resolvedNostrSender(
            senderPubkey: normalizedSender,
            convKey: conversationPeerID,
            isGeohashDM: false
        )
        let senderName = resolvedSender.name
        let rawMessage = BitchatMessage(
            id: messageID,
            sender: senderName,
            content: content,
            timestamp: messageTimestamp,
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: conversationPeerID,
            deliveryStatus: .delivered(to: context.nickname, at: Date())
        )
        let message = resolvedSender.hasKnownNickname ? processActionMessage(rawMessage) : rawMessage

        if context.absorbFinalizedPrivateVoiceNote(message) {
            PushNotificationExtensionBridge.recordSeenEventIDs([messageID])
            return (conversationPeerID, false)
        }

        guard context.appendPrivateMessage(message, to: conversationPeerID) else {
            return (conversationPeerID, false)
        }
        context.recordPendingPushHandoffAck(messageID)
        PushNotificationExtensionBridge.recordSeenEventIDs([messageID])
        return (conversationPeerID, true)
    }

    func resolvedNostrSenderName(senderPubkey: String, convKey: PeerID) -> String {
        resolvedNostrSender(senderPubkey: senderPubkey, convKey: convKey, isGeohashDM: false).name
    }

    private func resolvedNostrSender(
        senderPubkey: String,
        convKey: PeerID,
        isGeohashDM: Bool
    ) -> (name: String, hasKnownNickname: Bool) {
        guard let context else { return ("anon#\(senderPubkey.suffix(4))", false) }
        if let noiseKey = convKey.noiseKey,
           let favoriteNickname = context.favoriteRelationship(forNoiseKey: noiseKey)?.peerNickname.trimmedOrNilIfEmpty {
            return (favoriteNickname, true)
        }
        if !convKey.isGeoDM,
           let hybridNick = context.hybridSenderNickname(for: convKey, noiseKey: convKey.noiseKey)?.trimmedOrNilIfEmpty {
            return (hybridNick, true)
        }
        if !isGeohashDM,
           context.geohashForGeoDM(convKey) == nil,
           let profileName = context.cachedNostrProfileName(for: senderPubkey)?.trimmedOrNilIfEmpty {
            if convKey.noiseKey != nil {
                return (profileName, true)
            }
            let suffix = String(senderPubkey.lowercased().suffix(4))
            return ("\(profileName)#\(suffix)", true)
        }
        return (
            context.displayNameForNostrPubkey(senderPubkey),
            context.hasKnownGeohashNickname(for: senderPubkey)
        )
    }


    func handlePrivateMessage(_ message: BitchatMessage) {
        guard let context else { return }
        SecureLogger.debug("📥 handlePrivateMessage called for message from \(message.sender)", category: .session)
        // Every inbound path stamps the sender ID. A nickname is self-chosen
        // and not unique, so it never stands in for a missing ID.
        guard let senderPeerID = message.senderPeerID else {
            SecureLogger.warning("⚠️ Could not get peer ID for sender \(message.sender)", category: .session)
            return
        }

        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if NotificationServiceProcessor.isFavoriteControlContent(trimmed) {
            handleFavoriteNotification(trimmed, from: senderPeerID, senderNickname: message.sender)
            return
        }

        // Courier mail uses the Noise-key ID when the short ID has no mesh
        // registry entry. Both IDs identify the same peer's conversation.
        // The joined chat stays on the short ID if that peer is connected.
        let deleted = accountConversationAliases(for: senderPeerID).contains { alias in
            context.isDeletedPrivateMessage(
                messageID: message.id, peerID: alias, senderPubkey: nil, timestamp: message.timestamp
            )
        }
        guard !deleted else { return }
        let peerID = consolidateAccountConversationAliases(for: senderPeerID, rewritingSenderPeerIDs: false)
        migratePrivateChatsIfNeeded(for: peerID)

        if peerID.id.count == 16, let peerNoiseKey = context.noisePublicKey(for: peerID) {
            let stableKeyHex = PeerID(hexData: peerNoiseKey)
            let nostrMessages = context.privateMessages(for: stableKeyHex)
            if stableKeyHex != peerID,
               !nostrMessages.isEmpty {
                // Store migration dedups by ID, keeps timestamp order, and
                // removes the stable-key chat.
                context.migratePrivateChat(from: stableKeyHex, to: peerID)

                SecureLogger.info(
                    "📥 Consolidated \(nostrMessages.count) Nostr messages from stable key to ephemeral peer \(peerID)",
                    category: .session
                )
            }
        }

        if isDuplicateMessage(message.id, targetPeerID: peerID) {
            return
        }

        let processedMessage = context.hasKnownBLEPeerNickname(for: peerID)
            ? processActionMessage(message)
            : message

        addMessageToPrivateChatsIfNeeded(processedMessage, targetPeerID: peerID)
        PushNotificationExtensionBridge.recordSeenEventIDs([processedMessage.id])

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == peerID
        if isViewing, context.networkActivationAllowed {
            if !context.sendReadReceiptsEnabled {
                // Receipts are off: record the read as handled, so turning
                // receipts on later never sends a READ for it after the fact.
                context.markReadReceiptWithheld(processedMessage.id, in: peerID)
            } else if !context.hasHandledRead(processedMessage.id, in: peerID) {
                let receipt = ReadReceipt(
                    originalMessageID: processedMessage.id,
                    readerID: context.myPeerID,
                    readerNickname: context.nickname
                )
                if context.routeReadReceipt(receipt, to: peerID) {
                    context.markReadReceiptSent(processedMessage.id, in: peerID)
                }
            }
        } else if !isViewing {
            context.markPrivateChatUnread(peerID, firstUnreadMessageID: processedMessage.id)
            let isReactionOff = MessageInteractionCodec.isReactionToggleOff(
                content: message.content,
                matchingActor: { $0.senderPeerID != context.myPeerID && $0.sender != context.nickname },
                in: context.privateMessages(for: peerID)
            )
            if !isReactionOff {
                let isCatchUp = Date().timeIntervalSince(processedMessage.timestamp) > TransportConfig.notificationCatchUpThresholdSeconds
                context.notifyPrivateMessage(
                    from: message.sender,
                    message: processedMessage.content,
                    peerID: peerID,
                    isCatchUp: isCatchUp
                )
            }
        }

        // Once bilateral consent exists (mutual 1:1 DM or mutual contact), exchange
        // signed Nostr routing keys over the authenticated Noise session so future
        // DMs work seamlessly over Nostr when out of Bluetooth range.
        maybeExchangeNostrRouteOverNoise(with: peerID)
    }


    /// O(1)-per-conversation dedup via the store's message-ID indexes,
    /// limited to the target peer's own threads, including a `nostr_`
    /// account thread whose key is now bound to the peer's Noise key.
    func isDuplicateMessage(_ messageId: String, targetPeerID: PeerID) -> Bool {
        guard let context else { return false }
        return peerThreadsContainMessage(messageId, in: targetPeerID, aliasesOf: targetPeerID)
            || context.privateChatsContainMessage(withID: messageId, inAnyOf: boundNostrThreads(of: targetPeerID))
    }

    /// Account `nostr_` threads (no location geohash) whose sender key an
    /// authenticated binding (favorite or learned route) ties to `peerID`'s
    /// Noise key. Such a thread can still hold a message that the peer now
    /// resends over mesh. Location threads stay apart: they belong to
    /// another of our identities.
    private func boundNostrThreads(of peerID: PeerID) -> [PeerID] {
        guard let context, let noiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID) else { return [] }
        return context.boundAccountNostrThreads(forNoiseKey: noiseKey)
    }

    /// Whether this peer's own threads (`conversationPeerID` and the
    /// authenticated aliases of `peerID`) already hold `messageID`. Dedup
    /// never looks at other peers' threads: there the same ID is another
    /// message. Hiding that copy would mean its READ never goes out, which
    /// shows the sender that both threads reach one person.
    private func peerThreadsContainMessage(
        _ messageID: String,
        in conversationPeerID: PeerID,
        aliasesOf peerID: PeerID,
        accountPubkey: String? = nil
    ) -> Bool {
        guard let context else { return false }
        var threads = accountConversationAliases(for: peerID, accountPubkey: accountPubkey)
        if !threads.contains(conversationPeerID) {
            threads.append(conversationPeerID)
        }
        return context.privateChatsContainMessage(withID: messageID, inAnyOf: threads)
    }

    func addMessageToPrivateChatsIfNeeded(_ message: BitchatMessage, targetPeerID: PeerID) {
        // Store upsert replaces in place by message ID or inserts in
        // timestamp order; the old per-append sanitize re-sort is obsolete.
        context?.upsertPrivateMessage(message, in: targetPeerID)
    }


    private func processActionMessage(_ message: BitchatMessage) -> BitchatMessage {
        guard let content = message.privateActionContent else { return message }
        return BitchatMessage(
            id: message.id,
            sender: "system",
            content: content,
            timestamp: message.timestamp,
            isRelay: message.isRelay,
            originalSender: message.originalSender,
            isPrivate: message.isPrivate,
            recipientNickname: message.recipientNickname,
            senderPeerID: message.senderPeerID,
            mentions: message.mentions,
            deliveryStatus: message.deliveryStatus,
            isBridged: message.isBridged
        )
    }

    private func processSelfCopyActionMessage(
        _ message: BitchatMessage,
        peerNickname: String
    ) -> BitchatMessage {
        guard let content = message.privateSelfActionContent(peerNickname: peerNickname) else {
            return message
        }
        return BitchatMessage(
            id: message.id,
            sender: "system",
            content: content,
            timestamp: message.timestamp,
            isRelay: message.isRelay,
            originalSender: message.originalSender,
            isPrivate: message.isPrivate,
            recipientNickname: message.recipientNickname,
            senderPeerID: message.senderPeerID,
            mentions: message.mentions,
            deliveryStatus: message.deliveryStatus,
            isBridged: message.isBridged
        )
    }


    func isMessageBlocked(_ message: BitchatMessage) -> Bool {
        guard let context else { return false }
        if let peerID = message.senderPeerID {
            if context.isPeerBlocked(peerID) { return true }
            if peerID.isGeoChat || peerID.isGeoDM,
               let full = context.nostrKeyMapping[peerID]?.lowercased(),
               context.isNostrBlocked(pubkeyHexLowercased: full) {
                return true
            }
        }
        return false
    }
}
