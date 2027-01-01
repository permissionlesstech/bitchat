//
// ChatPrivateConversationCoordinator+ReceiptsAndRoutes.swift
// bitchat
//

import BitFoundation
import BitLogger
import Foundation

extension ChatPrivateConversationCoordinator {
    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        handleDeliveryReceipt(payload, senderPubkey: senderPubkey, convKey: convKey, isRead: false)
    }

    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        handleDeliveryReceipt(payload, senderPubkey: senderPubkey, convKey: convKey, isRead: true)
    }

    private func handleDeliveryReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID, isRead: Bool) {
        guard let context else { return }
        if context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased())
            || (convKey.noiseKey != nil && context.isPeerBlocked(convKey)) {
            return
        }
        guard let messageID = String(data: payload.data, encoding: .utf8) else { return }

        let aliases = accountConversationAliases(for: convKey, accountPubkey: senderPubkey)
        let isAccountDM = !convKey.isGeoDM || NostrPeerInteropStore.shared.accountDMMode(
            for: convKey, mappedPubkey: senderPubkey, geohash: context.geohashForGeoDM(convKey)
        ) != nil
        let clearedRetainedMessage = isAccountDM && context.markMessageDelivered(messageID, for: aliases)
        let isOutgoingMessage = context.isOutgoingPrivateMessage(messageID, toAny: Set(aliases))
        let label = isRead ? "READ" : "DELIVERED"
        if isOutgoingMessage {
            let conversationPeerID = consolidateAccountConversationAliases(for: convKey, accountPubkey: senderPubkey)
            let displayName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)
            let status: DeliveryStatus = isRead
                ? .read(by: displayName, at: Date())
                : .delivered(to: displayName, at: Date())
            _ = context.setPrivateDeliveryStatus(
                status,
                forMessageID: messageID,
                peerID: conversationPeerID
            )
            context.confirmPrivateMediaDelivery(messageID)
            SecureLogger.info(
                "GeoDM: recv \(label) for mid=\(messageID.prefix(8))… from=\(senderPubkey.prefix(8))…",
                category: .session
            )
        } else {
            if clearedRetainedMessage {
                context.confirmPrivateMediaDelivery(messageID)
            }
            if context.shouldBufferUnmatchedDeliveryReceipt {
                let displayName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)
                let status: DeliveryStatus = isRead
                    ? .read(by: displayName, at: Date())
                    : .delivered(to: displayName, at: Date())
                context.bufferPendingDeliveryReceipt(
                    messageID: messageID,
                    status: status,
                    from: Set(aliases),
                    senderPubkey: isAccountDM ? senderPubkey : nil,
                    isAccountScoped: isAccountDM
                )
                SecureLogger.debug(
                    "GeoDM: buffered early \(label) mid=\(messageID.prefix(8))… awaiting history restore",
                    category: .session
                )
            } else if clearedRetainedMessage {
                SecureLogger.debug(
                    "GeoDM: recv \(label) for cleared mid=\(messageID.prefix(8))… from=\(senderPubkey.prefix(8))…",
                    category: .session
                )
            } else {
                // A stale ack for a message this device no longer tracks (dropped
                // outbox entry, cleared chat, or a peer re-acking after losing our
                // receipt) — expected occasionally, not actionable.
                SecureLogger.debug("GeoDM: \(isRead ? "read" : "delivered") ack for unknown mid=\(messageID.prefix(8))… conv=\(convKey)", category: .session)
            }
        }
    }

    func sendDeliveryAckIfNeeded(
        to messageId: String,
        senderPubKey: String,
        from id: NostrIdentity,
        in conversationPeerID: PeerID? = nil,
        messageTimestamp: Date? = nil,
        isGeohashDM: Bool = true
    ) {
        guard let context else { return }
        let key = NostrInboundDMKey(messageID: messageId, recipientPubkeyHex: id.publicKeyHex)
        guard !context.hasSentGeoDeliveryAck(messageId, fromIdentity: id.publicKeyHex) else {
            pendingDeliveryAcks.removeAll { $0.key == key }
            return
        }
        guard context.isNostrOutboundAllowed && context.isNostrRelayConnected else {
            queueDeferredDeliveryAck(
                messageID: messageId,
                senderPubKey: senderPubKey,
                from: id,
                in: conversationPeerID,
                messageTimestamp: messageTimestamp,
                isGeohashDM: isGeohashDM,
                consumesPushHandoffAck: false
            )
            return
        }
        pendingDeliveryAcks.removeAll { $0.key == key }
        guard context.markGeoDeliveryAckSent(messageId, fromIdentity: id.publicKeyHex) else { return }
        deliveryAckMetadataByKey.set(
            key,
            value: DeliveryAckMetadata(
                conversationPeerID: conversationPeerID,
                messageTimestamp: messageTimestamp,
                isGeohashDM: isGeohashDM
            )
        )
        context.sendGeohashDeliveryAck(for: messageId, toRecipientHex: senderPubKey, from: id)
    }

    /// Re-queues a Nostr DELIVERED ACK that failed to get NIP-01 `OK`
    /// (e.g. relay disconnected mid-flight, app backgrounded, or transient
    /// rate-limit rejection), bounded by `maxDeliveryAckRetryAttempts`.
    func handleDeliveryAckSendFailed(
        messageID: String,
        senderPubKey: String,
        from identity: NostrIdentity,
        in fallbackPeerID: PeerID? = nil,
        consumesPushHandoffAck: Bool = false
    ) {
        guard let context else { return }
        let key = NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identity.publicKeyHex)
        context.unmarkGeoDeliveryAckSent(messageID, fromIdentity: identity.publicKeyHex)
        let priorRetries = deliveryAckRetryCountByKey.value(for: key) ?? 0
        guard priorRetries < Self.maxDeliveryAckRetryAttempts else { return }
        deliveryAckRetryCountByKey.set(key, value: priorRetries + 1)
        let metadata = deliveryAckMetadataByKey.value(for: key)
        queueDeferredDeliveryAck(
            messageID: messageID,
            senderPubKey: senderPubKey,
            from: identity,
            in: metadata?.conversationPeerID ?? fallbackPeerID,
            messageTimestamp: metadata?.messageTimestamp,
            isGeohashDM: metadata?.isGeohashDM ?? (fallbackPeerID?.isGeoDM ?? false),
            consumesPushHandoffAck: consumesPushHandoffAck
        )
        if context.isNostrOutboundAllowed && context.isNostrRelayConnected {
            scheduleDeliveryAckRetryIfNeeded()
        }
    }

    private func scheduleDeliveryAckRetryIfNeeded(delaySeconds: TimeInterval = 5.0) {
        guard deliveryAckRetryTask == nil, !pendingDeliveryAcks.isEmpty else { return }
        let generation = wipeGeneration
        deliveryAckRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.wipeGeneration == generation else { return }
            self.deliveryAckRetryTask = nil
            self.flushPendingDeliveryAcks()
        }
    }

    func hasDeferredDeliveryAck(for key: NostrInboundDMKey) -> Bool {
        pendingDeliveryAcks.contains { $0.key == key }
    }

    func queueDeferredDeliveryAck(
        messageID: String,
        senderPubKey: String,
        from identity: NostrIdentity,
        in conversationPeerID: PeerID?,
        messageTimestamp: Date?,
        isGeohashDM: Bool,
        consumesPushHandoffAck: Bool
    ) {
        let key = NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identity.publicKeyHex)
        if let idx = pendingDeliveryAcks.firstIndex(where: { $0.key == key }) {
            if consumesPushHandoffAck {
                pendingDeliveryAcks[idx].consumesPushHandoffAck = true
            }
            return
        }
        if pendingDeliveryAcks.count >= Self.pendingDeliveryAckCap {
            pendingDeliveryAcks.removeFirst()
        }
        pendingDeliveryAcks.append(
            PendingDeliveryAck(
                key: key,
                messageID: messageID,
                senderPubKey: senderPubKey,
                identity: identity,
                conversationPeerID: conversationPeerID,
                messageTimestamp: messageTimestamp,
                isGeohashDM: isGeohashDM,
                consumesPushHandoffAck: consumesPushHandoffAck,
                queuedAt: Date()
            )
        )
    }

    func flushPendingDeliveryAcks(now: Date = Date()) {
        guard let context, !pendingDeliveryAcks.isEmpty else { return }
        pendingDeliveryAcks.removeAll { now.timeIntervalSince($0.queuedAt) > 24 * 60 * 60 }
        guard !pendingDeliveryAcks.isEmpty,
              context.isNostrOutboundAllowed,
              context.isNostrRelayConnected else { return }

        let queued = pendingDeliveryAcks
        pendingDeliveryAcks.removeAll()
        for item in queued {
            if context.isNostrBlocked(pubkeyHexLowercased: item.senderPubKey.lowercased())
                || (item.conversationPeerID?.noiseKey != nil && context.isPeerBlocked(item.conversationPeerID!)) {
                continue
            }
            if let peer = item.conversationPeerID,
               let timestamp = item.messageTimestamp,
               context.isDeletedPrivateMessage(
                   messageID: item.messageID,
                   peerID: peer,
                   senderPubkey: item.senderPubKey,
                   timestamp: timestamp
               ) {
                continue
            }
            if !item.isGeohashDM,
               let currentIdentity = context.currentNostrIdentity(),
               currentIdentity.publicKeyHex.lowercased() != item.identity.publicKeyHex.lowercased() {
                continue
            }
            if item.consumesPushHandoffAck {
                guard context.consumePendingPushHandoffAck(item.messageID) else { continue }
            }
            sendDeliveryAckIfNeeded(
                to: item.messageID,
                senderPubKey: item.senderPubKey,
                from: item.identity,
                in: item.conversationPeerID,
                messageTimestamp: item.messageTimestamp,
                isGeohashDM: item.isGeohashDM
            )
        }
    }

    /// Sends a READ for `messageId` from `id` unless `peerID`'s thread
    /// already handled that read. Requires at least one connected DM relay so
    /// momentarily disconnected sends stay unmarked for reconnect retry.
    func sendReadReceiptIfNeeded(to messageId: String, senderPubKey: String, from id: NostrIdentity, in peerID: PeerID) {
        guard let context,
              context.isNostrOutboundAllowed,
              context.isNostrRelayConnected,
              context.markReadReceiptSent(messageId, in: peerID) else { return }
        context.sendGeohashReadReceipt(messageId, toRecipientHex: senderPubKey, from: id, in: peerID)
    }


    /// Clears the per-connection sent guard when a BLE peer disconnects so
    /// the next BLE encounter can re-exchange if either side missed it.
    func clearNostrRouteExchangeSent(for peerNoiseKey: Data) {
        sentNostrRouteExchanges.remove(peerNoiseKey)
        routeRefreshPeers.remove(peerNoiseKey)
        lastRouteRefreshReply.removeValue(forKey: peerNoiseKey)
    }

    func resetNostrRouteExchangesForStealth(learnedRouteNoiseKeys: [Data] = []) {
        routeRefreshPeers.formUnion(learnedRouteNoiseKeys)
        routeRefreshPeers.formUnion(sentNostrRouteExchanges)
        sentNostrRouteExchanges.removeAll()
        lastRouteRefreshReply.removeAll()
    }

    /// Processes a signed `NoisePayloadType.nostrRouteExchange` received over
    /// an authenticated Noise session. Requires Everyday Mode, local DM/contact
    /// consent, and a valid Schnorr proof binding the peer's Nostr npub to the
    /// exact Noise static key of this session.
    func handleNostrRouteExchangePayload(from peerID: PeerID, payload: Data) {
        guard let context,
              !context.isStealthMode,
              let payloadString = String(data: payload, encoding: .utf8),
              let peerNoiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID),
              peerNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            return
        }
        let myNoiseKey = context.myNoisePublicKey()
        guard peerNoiseKey != myNoiseKey else { return }

        let shortPeerID = peerID.toShort()
        let stablePeerID = PeerID(hexData: peerNoiseKey)
        guard !context.isPeerBlocked(peerID),
              !context.isPeerBlocked(shortPeerID),
              !context.isPeerBlocked(stablePeerID) else {
            return
        }

        // Reject unsolicited BLE strangers so zero-interaction passersby cannot
        // plant persistent route state or trigger hybrid Nostr/Tor activation.
        guard hasSentDMMessage(to: peerID, peerNoiseKey: peerNoiseKey)
                || context.favoriteRelationship(forNoiseKey: peerNoiseKey)?.isFavorite == true
                || context.hasStoredNostrPeerRoute(forNoiseKey: peerNoiseKey) else {
            return
        }

        let senderNickname = context.peerNickname(for: peerID) ?? ""
        guard let verified = FriendInvite.parseFavoriteAcceptancePayload(
            payloadString,
            expectedSenderPubkeyHex: nil,
            nickname: senderNickname
        ) else {
            SecureLogger.warning("⚠️ Dropping invalid signed Nostr route exchange from \(peerID.id.prefix(8))…", category: .security)
            return
        }
        guard verified.noisePublicKey == peerNoiseKey else {
            SecureLogger.warning("🚫 Dropping Nostr route exchange with mismatched Noise key from \(peerID.id.prefix(8))…", category: .security)
            return
        }
        guard let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: verified.nostrNpub),
              !context.isNostrBlocked(pubkeyHexLowercased: nostrHex) else {
            return
        }
        if let existingOwner = context.favoriteNoiseKey(forNostrPubkey: verified.nostrNpub),
           existingOwner != peerNoiseKey {
            SecureLogger.warning("🚫 Dropping Nostr route exchange claiming another peer's npub", category: .security)
            return
        }

        context.storeNostrPeerRoute(
            noiseKey: peerNoiseKey,
            nostrPubkey: verified.nostrNpub,
            nickname: senderNickname,
            authenticatedOverNoise: true
        )
        // A held notice from before still says that its sender favorited the
        // user. The Nostr key in it is older than this one, so it goes.
        for index in heldFavoriteNotices.indices
        where heldFavoriteNotices[index].noiseKey == peerNoiseKey
            && heldFavoriteNotices[index].senderNostrPubkeyHex == nil {
            heldFavoriteNotices[index].content = "[FAVORITED]"
            heldFavoriteNotices[index].signedNostrPubkeyHex = nostrHex
        }
        SecureLogger.info("🌐 Learned verified Nostr DM route over Noise for \(peerID.id.prefix(8))…", category: .session)

        // Reciprocate when bilateral 1:1 DM or mutual contact consent exists.
        let requestsRefresh = payloadString.hasSuffix(Self.routeRefreshRequest)
        maybeExchangeNostrRouteOverNoise(with: peerID, replyingToRefresh: requestsRefresh)
    }

    func maybeExchangeNostrRouteOverNoise(with peerID: PeerID) {
        maybeExchangeNostrRouteOverNoise(with: peerID, replyingToRefresh: false)
    }

    private func maybeExchangeNostrRouteOverNoise(with peerID: PeerID, replyingToRefresh: Bool) {
        guard let context,
              !context.isStealthMode,
              !peerID.isGeoDM, !peerID.isGroup,
              context.isPeerConnected(peerID) || context.isPeerReachable(peerID),
              let peerNoiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID),
              peerNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
              peerNoiseKey != context.myNoisePublicKey(),
              replyingToRefresh || !sentNostrRouteExchanges.contains(peerNoiseKey) else {
            return
        }
        let now = Date()
        if replyingToRefresh, let last = lastRouteRefreshReply[peerNoiseKey],
           now.timeIntervalSince(last) < Self.routeRefreshReplyInterval { return }
        let shortPeerID = peerID.toShort()
        let stablePeerID = PeerID(hexData: peerNoiseKey)
        guard !context.isPeerBlocked(peerID),
              !context.isPeerBlocked(shortPeerID),
              !context.isPeerBlocked(stablePeerID),
              isEligibleForNostrRouteExchange(with: peerID, peerNoiseKey: peerNoiseKey) else {
            return
        }
        guard let myNostrIdentity = context.currentNostrIdentity() else { return }
        let myNoiseKey = context.myNoisePublicKey()
        let mySigningKey = context.mySigningPublicKey()
        guard myNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
              mySigningKey.count == 32,
              let signed = FriendInvite.makeSigned(
                  nickname: context.nickname,
                  noisePublicKey: myNoiseKey,
                  signingPublicKey: mySigningKey,
                  nostrIdentity: myNostrIdentity,
                  signWithEd25519: { context.noiseSignData($0) }
              ) else {
            return
        }
        // Existing clients parse the signed bundle and ignore trailing fields.
        // Updated recipients answer a refresh even if they already sent once;
        // the reply has no request marker, so it cannot make a reply loop.
        var payload = signed.favoriteAcceptancePayload()
        if routeRefreshPeers.remove(peerNoiseKey) != nil && !replyingToRefresh {
            payload += Self.routeRefreshRequest
        }
        if replyingToRefresh { lastRouteRefreshReply[peerNoiseKey] = now }
        sentNostrRouteExchanges.insert(peerNoiseKey)
        context.sendNostrRouteExchangePayload(Data(payload.utf8), to: peerID)
    }

    /// True when we may share our signed Nostr route with `peerID` over Noise:
    /// requires bilateral consent — either both sides have exchanged a 1:1 DM
    /// or the contact relationship is mutual (`isMutual`).
    private func isEligibleForNostrRouteExchange(with peerID: PeerID, peerNoiseKey: Data) -> Bool {
        guard let context else { return false }
        if hasMutualDMConversation(with: peerID, peerNoiseKey: peerNoiseKey) {
            return true
        }
        if context.favoriteRelationship(forNoiseKey: peerNoiseKey)?.isMutual == true {
            return true
        }
        return false
    }

    private func hasSentDMMessage(to peerID: PeerID, peerNoiseKey: Data) -> Bool {
        guard let context else { return false }
        let aliases = Set([peerID, peerID.toShort(), PeerID(hexData: peerNoiseKey)])
        for alias in aliases {
            if context.privateMessages(for: alias).contains(where: {
                $0.sender != "system" && $0.senderPeerID == context.myPeerID
            }) {
                return true
            }
        }
        return false
    }

    /// True when both we and `peerID` have sent at least one non-system message
    /// in this 1:1 conversation (mutual conversation consent).
    private func hasMutualDMConversation(with peerID: PeerID, peerNoiseKey: Data) -> Bool {
        guard let context else { return false }
        let aliases = Set([peerID, peerID.toShort(), PeerID(hexData: peerNoiseKey)])
        var hasOwnMessage = false
        var hasPeerMessage = false
        for alias in aliases {
            for message in context.privateMessages(for: alias) where message.sender != "system" {
                if message.senderPeerID == context.myPeerID {
                    hasOwnMessage = true
                } else {
                    hasPeerMessage = true
                }
                if hasOwnMessage && hasPeerMessage {
                    return true
                }
            }
        }
        return false
    }


    /// Applies an inbound `[FAVORITED]`/`[UNFAVORITED]` marker from either
    /// transport. `peerID` must resolve to a 32-byte noise key — a full 64-hex
    /// ID, one the unified peer list knows, or a cryptographically signed
    /// invite acceptance bundle matching `senderNostrPubkeyHex` on the account
    /// Nostr mailbox (never on geohash DMs); otherwise dropped.
    func handleFavoriteNotification(
        _ content: String,
        from peerID: PeerID,
        senderNickname: String,
        senderNostrPubkeyHex: String? = nil,
        isGeohashDM: Bool = false
    ) {
        guard !isGeohashDM, let context else { return }

        // Over Nostr, compare with stored npubs only after the stores loaded.
        if senderNostrPubkeyHex != nil, !context.nostrBindingStoresLoaded {
            let generation = wipeGeneration
            Task { @MainActor [weak self] in
                guard let self,
                      await self.context?.waitForNostrBindingStores() == true,
                      self.wipeGeneration == generation else { return }
                self.applyFavoriteNotification(
                    content,
                    from: peerID,
                    senderNickname: senderNickname,
                    senderNostrPubkeyHex: senderNostrPubkeyHex
                )
            }
            return
        }
        applyFavoriteNotification(
            content,
            from: peerID,
            senderNickname: senderNickname,
            senderNostrPubkeyHex: senderNostrPubkeyHex
        )
    }

    private func applyFavoriteNotification(
        _ content: String,
        from peerID: PeerID,
        senderNickname: String,
        senderNostrPubkeyHex: String?
    ) {
        guard let context else { return }
        let isFavorite = content.hasPrefix("[FAVORITED]")
        let parts = content.split(separator: ":", omittingEmptySubsequences: false)
        let expectedSenderHex = senderNostrPubkeyHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isAuthenticatedNostrSender = (expectedSenderHex?.isEmpty == false)

        var nostrPubkey: String?
        if isAuthenticatedNostrSender, let expectedHex = expectedSenderHex, parts.count > 1 {
            let rawNostr = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawNostr.isEmpty {
                if let normalizedNpub = FavoritesPersistenceService.normalizeNostrNpub(rawNostr) {
                    // Over Nostr, the embedded npub must match the NIP-17
                    // authenticated sender so a peer cannot spoof another
                    // person's npub into our favorites index.
                    guard FavoritesPersistenceService.nostrPubkeyHex(from: normalizedNpub) == expectedHex else {
                        SecureLogger.warning(
                            "🚫 Rejecting favorite notification with mismatched npub for sender \(expectedHex.prefix(8))…",
                            category: .security
                        )
                        return
                    }
                    nostrPubkey = normalizedNpub
                    SecureLogger.info("📝 Received Nostr npub in favorite notification: \(normalizedNpub.prefix(16))…", category: .session)
                } else {
                    SecureLogger.warning("⚠️ Ignoring invalid Nostr pubkey in favorite notification", category: .security)
                }
            }
        }

        let myNoiseKey = context.myNoisePublicKey()
        var resolvedNoiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        if !isFavorite {
            // A Nostr sender may have no known Noise key here. A notice from
            // the mesh is theirs when their Nostr key signed its Noise key.
            heldFavoriteNotices.removeAll {
                $0.noiseKey == resolvedNoiseKey
                    || (isAuthenticatedNostrSender
                        && ($0.senderNostrPubkeyHex == expectedSenderHex
                            || $0.signedNostrPubkeyHex == expectedSenderHex))
            }
        }
        if resolvedNoiseKey == nil,
           isFavorite,
           let expectedHex = expectedSenderHex, !expectedHex.isEmpty,
           let verifiedInvite = FriendInvite.parseFavoriteAcceptancePayload(
               content,
               expectedSenderPubkeyHex: expectedHex,
               nickname: senderNickname
           ) {
            guard verifiedInvite.noisePublicKey != myNoiseKey,
                  !context.isPeerBlocked(verifiedInvite.stablePeerID) else {
                SecureLogger.debug("🚫 Ignoring invite acceptance from self or blocked peer", category: .security)
                return
            }
            if let existingOwner = context.favoriteNoiseKey(forNostrPubkey: verifiedInvite.nostrNpub),
               existingOwner != verifiedInvite.noisePublicKey {
                SecureLogger.warning("🚫 Rejecting invite acceptance claiming an npub already bound to another peer", category: .security)
                return
            }
            // Reject conflicting npub bindings and block unauthenticated Nostr
            // hijacking of locally known BLE-only peers/favorites/group members.
            guard context.canBindNostrIdentityFromUnauthenticatedChannel(
                noiseKey: verifiedInvite.noisePublicKey,
                signingKey: verifiedInvite.signingPublicKey,
                nostrNpub: verifiedInvite.nostrNpub,
                hasVerifiedEd25519Binding: verifiedInvite.hasVerifiedEd25519Binding
            ) else {
                SecureLogger.warning("🚫 Rejecting invite acceptance with conflicting or unverified binding for a known Noise key", category: .security)
                return
            }
            // In Stealth Mode a person whom the user has not favorited leaves
            // no record on disk.
            if context.isStealthMode,
               context.favoriteRelationship(forNoiseKey: verifiedInvite.noisePublicKey)?.isFavorite != true {
                holdFavoriteNotice(HeldFavoriteNotice(
                    noiseKey: verifiedInvite.noisePublicKey,
                    content: content,
                    peerID: peerID,
                    senderNostrPubkeyHex: expectedSenderHex,
                    signedNostrPubkeyHex: nil,
                    isFromKnownPeer: false,
                    favoritesClearGeneration: context.favoritesClearGeneration
                ))
                return
            }
            context.registerVerifiedFriendInviteIdentity(
                verifiedInvite,
                pinSigningKey: verifiedInvite.hasVerifiedEd25519Binding
            )
            resolvedNoiseKey = verifiedInvite.noisePublicKey
            nostrPubkey = verifiedInvite.nostrNpub
        }

        guard let finalNoiseKey = resolvedNoiseKey,
              finalNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            SecureLogger.warning("⚠️ Cannot get Noise key for peer \(peerID)", category: .session)
            return
        }

        guard finalNoiseKey != myNoiseKey else { return }

        let stablePeerID = PeerID(hexData: finalNoiseKey)
        if context.isPeerBlocked(peerID) || context.isPeerBlocked(stablePeerID) {
            return
        }

        var signedNostrPubkeyHex: String?
        // Over BLE mesh (no NIP-17 sender authentication), never bind a bare
        // unauthenticated npub — a mesh peer could claim a victim's unbound
        // npub. Require a valid Schnorr binding proof matching `finalNoiseKey`.
        if !isAuthenticatedNostrSender, isFavorite {
            if let verifiedInvite = FriendInvite.parseFavoriteAcceptancePayload(
                content,
                expectedSenderPubkeyHex: nil,
                nickname: senderNickname
            ) {
                if verifiedInvite.noisePublicKey == finalNoiseKey {
                    nostrPubkey = verifiedInvite.nostrNpub
                    signedNostrPubkeyHex = FavoritesPersistenceService.nostrPubkeyHex(from: verifiedInvite.nostrNpub)
                    SecureLogger.info("📝 Verified signed Nostr npub over mesh: \(verifiedInvite.nostrNpub.prefix(16))…", category: .session)
                } else {
                    SecureLogger.warning(
                        "🚫 Ignoring mesh favorite npub binding with mismatched Noise key for \(peerID.id.prefix(8))…",
                        category: .security
                    )
                }
            } else if parts.count > 1, !String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                SecureLogger.debug(
                    "⚠️ Ignoring unauthenticated bare npub in mesh [FAVORITED] from \(peerID.id.prefix(8))…",
                    category: .security
                )
            }
        }

        // Prevent a peer from overwriting/hijacking another known peer's npub.
        if let candidateNpub = nostrPubkey,
           let existingOwner = context.favoriteNoiseKey(forNostrPubkey: candidateNpub),
           existingOwner != finalNoiseKey {
            SecureLogger.warning(
                "🚫 Ignoring spoofed npub in favorite notification from \(peerID.id.prefix(8))… (already owned by another peer)",
                category: .security
            )
            nostrPubkey = nil
        }

        // Over Nostr, never change the npub already stored for this Noise key.
        if isAuthenticatedNostrSender,
           let candidateNpub = nostrPubkey,
           context.storedNostrPubkeyDiffers(forNoiseKey: finalNoiseKey, from: candidateNpub) {
            SecureLogger.warning(
                "🚫 Ignoring Nostr npub that differs from the stored one for \(peerID.id.prefix(8))…",
                category: .security
            )
            nostrPubkey = nil
        }

        // In Stealth Mode only a peer the user favorited is recorded.
        if isFavorite, context.isStealthMode,
           context.favoriteRelationship(forNoiseKey: finalNoiseKey)?.isFavorite != true {
            holdFavoriteNotice(HeldFavoriteNotice(
                noiseKey: finalNoiseKey,
                content: content,
                peerID: stablePeerID,
                senderNostrPubkeyHex: expectedSenderHex,
                signedNostrPubkeyHex: signedNostrPubkeyHex,
                isFromKnownPeer: true,
                favoritesClearGeneration: context.favoritesClearGeneration
            ))
            return
        }

        // The sender signed a Nostr key in this notice and sent it over their
        // own Noise session. That outdates what they sent before, and a held
        // notice would put the earlier Nostr key back. A notice without such
        // a key leaves the stored one alone, in whichever order they apply.
        if isFavorite, !isAuthenticatedNostrSender, nostrPubkey != nil {
            heldFavoriteNotices.removeAll { $0.noiseKey == finalNoiseKey }
        }

        context.updatePeerFavoritedUs(
            noiseKey: finalNoiseKey,
            favorited: isFavorite,
            nickname: senderNickname,
            nostrPublicKey: nostrPubkey
        )

        if isFavorite, let nostrPubkey {
            context.storeNostrPeerRoute(
                noiseKey: finalNoiseKey,
                nostrPubkey: nostrPubkey,
                nickname: senderNickname,
                authenticatedOverNoise: !isAuthenticatedNostrSender
            )
            SecureLogger.info(
                "💾 Storing Nostr key association for \(senderNickname): \(nostrPubkey.prefix(16))...",
                category: .session
            )
        }
    }

    /// Keeps a notice in memory until the user favorites its sender. New
    /// Nostr keys cost nothing, so notices that only an invite ties to a
    /// Noise key have their own room and never push out a known peer's.
    private func holdFavoriteNotice(_ notice: HeldFavoriteNotice) {
        guard notice.content.utf8.count <= Self.heldFavoriteNoticeMaxBytes else { return }
        heldFavoriteNotices.removeAll { held in
            guard held.isFromKnownPeer == notice.isFromKnownPeer else { return false }
            // Anyone can name another person's Noise key in an invite.
            return notice.isFromKnownPeer
                ? held.noiseKey == notice.noiseKey
                : held.senderNostrPubkeyHex == notice.senderNostrPubkeyHex
        }
        heldFavoriteNotices.append(notice)
        let sameRoom = heldFavoriteNotices.indices.filter {
            heldFavoriteNotices[$0].isFromKnownPeer == notice.isFromKnownPeer
        }
        if sameRoom.count > Self.heldFavoriteNoticeCap {
            heldFavoriteNotices.remove(at: sameRoom[0])
        }
    }

    /// Drops the held notices of everyone who is blocked now. A block ends
    /// what a person said before it, also if the user unblocks them later.
    /// A held notice can be all that ties a person's Nostr key to them, so a
    /// block of the person takes that key along, as it does for a contact.
    func discardHeldFavoriteNoticesOfBlockedPeers() {
        guard !heldFavoriteNotices.isEmpty, let context else { return }
        let held = heldFavoriteNotices
        heldFavoriteNotices.removeAll()
        for notice in held {
            let nostrKeys = [notice.senderNostrPubkeyHex, notice.signedNostrPubkeyHex].compactMap { $0 }
            if context.isPeerBlocked(PeerID(hexData: notice.noiseKey)) {
                // A key that another contact uses stays with that contact.
                for key in nostrKeys
                where (context.favoriteNoiseKey(forNostrPubkey: key) ?? notice.noiseKey) == notice.noiseKey {
                    context.blockNostrKey(key, ofBlockedNoiseKey: notice.noiseKey)
                }
            } else if !nostrKeys.contains(where: { context.isNostrBlocked(pubkeyHexLowercased: $0) }) {
                heldFavoriteNotices.append(notice)
            }
        }
    }

    /// Handles the held notices of people whom the user has favorited since,
    /// with the same checks as a notice that arrives now.
    func applyHeldFavoriteNotices() {
        guard !heldFavoriteNotices.isEmpty, let context else { return }
        // A restore of another identity erases the contacts and then imports
        // its own, before the app reloads the identity. A notice from before
        // is not consent to that identity, so it must not reach its contacts.
        let clearGeneration = context.favoritesClearGeneration
        heldFavoriteNotices.removeAll { $0.favoritesClearGeneration != clearGeneration }
        let ready = heldFavoriteNotices.filter {
            context.favoriteRelationship(forNoiseKey: $0.noiseKey)?.isFavorite == true
        }
        guard !ready.isEmpty else { return }
        // Remove them first: a recorded notice changes the favorite again.
        let readyKeys = Set(ready.map(\.noiseKey))
        heldFavoriteNotices.removeAll { readyKeys.contains($0.noiseKey) }
        for notice in ready {
            if let sender = notice.senderNostrPubkeyHex,
               context.isNostrBlocked(pubkeyHexLowercased: sender) {
                continue
            }
            // The favorite has a newer name than the notice.
            guard let nickname = context.favoriteRelationship(forNoiseKey: notice.noiseKey)?.peerNickname else {
                continue
            }
            handleFavoriteNotification(
                notice.content,
                from: notice.peerID,
                senderNickname: nickname,
                senderNostrPubkeyHex: notice.senderNostrPubkeyHex
            )
        }
    }

    // Nicknames are self-chosen and not unique, so only a fingerprint match
    // migrates here. handlePrivateMessage joins key-derived aliases around
    // this call: a Noise-key ID's short ID before, a stable-key chat after.
    func migratePrivateChatsIfNeeded(for peerID: PeerID) {
        guard let context,
              context.privateMessages(for: peerID).isEmpty,
              let currentFp = context.getFingerprint(for: peerID) else {
            return
        }

        // Chats migrated wholesale go through the store's
        // `migrateConversation` intent; partially-migrated chats keep
        // their non-recent tail, so the recent messages are copied in
        // via ordered append (dedup by ID) instead.
        var partiallyMigratedMessages: [BitchatMessage] = []
        var oldPeerIDsToRemove: [PeerID] = []
        let cutoffTime = Date().addingTimeInterval(-TransportConfig.uiMigrationCutoffSeconds)

        for (oldPeerID, messages) in context.privateChats where oldPeerID != peerID {
            // Check fingerprint match BEFORE scanning/filtering the chat's messages.
            guard let oldFp = context.storedFingerprint(for: oldPeerID),
                  currentFp == oldFp,
                  !messages.isEmpty else {
                continue
            }
            let recentMessages = messages.filter { $0.timestamp > cutoffTime }
            guard !recentMessages.isEmpty else { continue }

            if recentMessages.count == messages.count {
                oldPeerIDsToRemove.append(oldPeerID)
            } else {
                context.reconcileDisappearingTimer(from: oldPeerID, to: peerID)
                partiallyMigratedMessages.append(contentsOf: recentMessages)
                SecureLogger.info(
                    "📦 Partially migrating \(recentMessages.count) of \(messages.count) messages from \(oldPeerID)",
                    category: .session
                )
            }

            SecureLogger.info(
                "📦 Migrating \(recentMessages.count) recent messages from old peer ID \(oldPeerID) to \(peerID) (fingerprint match)",
                category: .session
            )
        }

        if !oldPeerIDsToRemove.isEmpty {
            for oldID in oldPeerIDsToRemove {
                // The old behavior dropped the unread flag of removed
                // chats instead of transferring it; clear it before the
                // migration so the store doesn't carry it over.
                context.markPrivateChatRead(oldID)
                context.migratePrivateChat(from: oldID, to: peerID)
                context.clearStoredFingerprint(for: oldID)
            }

            context.handOffSelectedPrivateChat(from: oldPeerIDsToRemove, to: peerID)
        }

        for message in partiallyMigratedMessages {
            context.appendPrivateMessage(message, to: peerID)
        }
    }
}
