import BitFoundation
import BitLogger
import Foundation

@MainActor
protocol ChatPrivateMediaDeliveryConfirming: AnyObject {
    func confirmPrivateMediaDelivery(_ messageID: String)
}

extension ChatViewModel: ChatPrivateMediaDeliveryConfirming {}

extension ChatPrivateConversationContext {
    func confirmPrivateMediaDelivery(_ messageID: String) {
        if let confirming = self as? any ChatPrivateMediaDeliveryConfirming {
            confirming.confirmPrivateMediaDelivery(messageID)
        } else if let delivery = self as? any ChatDeliveryContext {
            delivery.confirmPrivateMediaDelivery(messageID)
        }
    }
}

@MainActor
final class ChatPrivateConversationCoordinator {
    weak var context: (any ChatPrivateConversationContext)?

    // Outbox retries re-wrap the same message in fresh gift-wrap events, so
    // relay-level event-ID dedup can't catch them; track inbound Nostr DM
    // message IDs per receiving identity so each copy past the first costs
    // one (already-deduped) ack check and nothing else.
    private static let seenInboundGeoDMCap = 512
    var seenInboundGeoDMs = BoundedCache<NostrInboundDMKey, Void>(capacity: seenInboundGeoDMCap)

    private struct PendingGeoDM {
        let messageID: String
        let peerID: PeerID
        let content: String
        let recipientHex: String
        let geohash: String
        let createdAt: Date
        var attempts: Int = 0
    }
    struct PendingDeliveryAck {
        let key: NostrInboundDMKey
        let messageID: String
        let senderPubKey: String
        let identity: NostrIdentity
        let conversationPeerID: PeerID?
        let messageTimestamp: Date?
        let isGeohashDM: Bool
        var consumesPushHandoffAck: Bool
        let queuedAt: Date
    }
    struct DeliveryAckMetadata {
        let conversationPeerID: PeerID?
        let messageTimestamp: Date?
        let isGeohashDM: Bool
    }
    static let pendingDeliveryAckCap = 256
    static let maxDeliveryAckRetryAttempts = 4
    private var pendingGeohashDMs: [PendingGeoDM] = []
    var pendingDeliveryAcks: [PendingDeliveryAck] = []
    var deliveryAckMetadataByKey = BoundedCache<NostrInboundDMKey, DeliveryAckMetadata>(capacity: pendingDeliveryAckCap)
    var deliveryAckRetryCountByKey = BoundedCache<NostrInboundDMKey, Int>(capacity: pendingDeliveryAckCap)
    private var inFlightGeoDMIDs: Set<String> = []
    private var geoDMRetryTask: Task<Void, Never>?
    var deliveryAckRetryTask: Task<Void, Never>?
    var wipeGeneration: UInt64 = 0
    var geoDMWipeGeneration: UInt64 = 0
    /// Noise keys to which we already sent our signed `nostrRouteExchange`
    /// this session, preventing repeated sends on every message.
    var sentNostrRouteExchanges: Set<Data> = []
    var routeRefreshPeers: Set<Data> = []
    var lastRouteRefreshReply: [Data: Date] = [:]
    static let routeRefreshRequest = ":route-refresh-v1"
    static let routeRefreshReplyInterval: TimeInterval = 10

    init(context: any ChatPrivateConversationContext) {
        self.context = context
    }

    deinit {
        geoDMRetryTask?.cancel()
        deliveryAckRetryTask?.cancel()
    }

    func resetForPanic() {
        wipeGeneration &+= 1
        geoDMWipeGeneration &+= 1
        geoDMRetryTask?.cancel()
        geoDMRetryTask = nil
        deliveryAckRetryTask?.cancel()
        deliveryAckRetryTask = nil
        pendingGeohashDMs.removeAll()
        pendingDeliveryAcks.removeAll()
        deliveryAckMetadataByKey.removeAll()
        deliveryAckRetryCountByKey.removeAll()
        inFlightGeoDMIDs.removeAll()
        sentNostrRouteExchanges.removeAll()
        routeRefreshPeers.removeAll()
        lastRouteRefreshReply.removeAll()
        seenInboundGeoDMs.removeAll()
    }

    /// Cancels queued and deferred-connect geohash DMs bound to a retired device
    /// seed, reconciles already-published in-flight wraps when their relay `OK`
    /// arrives, and clears derived-pubkey deferred acks and inbound dedup slots
    /// while preserving account DM entries for `preservingAccountPubkeyHex`.
    func resetGeohashStateForSeedChange(preservingAccountPubkeyHex: String? = nil) {
        geoDMWipeGeneration &+= 1
        geoDMRetryTask?.cancel()
        geoDMRetryTask = nil
        let failedReason = String(
            localized: "content.delivery.reason.not_delivered",
            comment: "Failure reason shown when the router gave up delivering a message"
        )
        let wasInFlight = inFlightGeoDMIDs
        let queuedItems = pendingGeohashDMs
        pendingGeohashDMs.removeAll()
        inFlightGeoDMIDs.removeAll()
        // Cancel any `.nostrGeo` wraps parked in `confirmedSends` awaiting socket
        // connect before they can publish under the retired persona; their
        // `completion(false)` callback transitions them to `.failed` immediately,
        // while sends already transmitted to a connected relay reconcile on `OK`.
        context?.cancelDeferredGeohashRelaySends()
        if let context {
            for item in queuedItems where !wasInFlight.contains(item.messageID) {
                context.setPrivateDeliveryStatus(
                    .failed(reason: failedReason),
                    forMessageID: item.messageID,
                    peerID: item.peerID
                )
            }
        }
        let preserved = preservingAccountPubkeyHex?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // Acks that wait for Nostr to come back must not sign as a retired persona.
        pendingDeliveryAcks.removeAll { $0.key.recipientPubkeyHex != preserved }
        for key in Array(seenInboundGeoDMs.allValues.keys) where key.recipientPubkeyHex != preserved {
            seenInboundGeoDMs.remove(key)
        }
    }

    private static func blockedDeliveryReason() -> String {
        String(localized: "content.delivery.reason.blocked", comment: "Failure reason when the user is blocked")
    }

    private func cancelGeoDMRetryIfEmpty() {
        guard pendingGeohashDMs.isEmpty else { return }
        geoDMRetryTask?.cancel()
        geoDMRetryTask = nil
    }

    /// Discards queued GeoDMs for `peerID` (e.g. when a GeoDM thread is cleared
    /// or deleted) so a later relay reconnect cannot send discarded drafts.
    func discardPendingGeohashDMs(for peerID: PeerID) {
        pendingGeohashDMs.removeAll { $0.peerID == peerID }
        cancelGeoDMRetryIfEmpty()
    }

    /// Discards a single queued GeoDM by `messageID`.
    func discardPendingGeohashDM(messageID: String) {
        pendingGeohashDMs.removeAll { $0.messageID == messageID }
        cancelGeoDMRetryIfEmpty()
    }

    /// Removes any queued GeoDMs addressed to a Nostr pubkey that is now blocked
    /// and marks still-present thread rows as failed instead of leaving them `.sending`.
    func pruneBlockedPendingGeohashDMs() {
        guard !pendingGeohashDMs.isEmpty, let context else { return }
        pendingGeohashDMs.removeAll { item in
            guard context.isNostrBlocked(pubkeyHexLowercased: item.recipientHex.lowercased()) else {
                return false
            }
            context.setPrivateDeliveryStatus(
                .failed(reason: Self.blockedDeliveryReason()),
                forMessageID: item.messageID,
                peerID: item.peerID
            )
            return true
        }
        cancelGeoDMRetryIfEmpty()
    }

    /// Returns `false` if the identity `recipientPubkeyHex` already handled
    /// this message ID. The same ID sent to another of our identities is a
    /// new message for that identity: dropping it would withhold its
    /// DELIVERED ack and show the sender that both identities are ours.
    func markInboundGeoDMSeen(_ messageId: String, recipientPubkeyHex: String) -> Bool {
        seenInboundGeoDMs.set(
            NostrInboundDMKey(messageID: messageId, recipientPubkeyHex: recipientPubkeyHex),
            value: (),
            refreshOrder: false
        )
    }

    /// Join the routing ID and Noise key. A virtual account conversation can
    /// join them once the full, authenticated Nostr sender is bound to this
    /// Noise key. Conversations using a location identity stay separate.
    func accountConversationAliases(for peerID: PeerID, accountPubkey: String? = nil) -> [PeerID] {
        guard let context, peerID.prefix == .empty, peerID.isShort || peerID.isNoiseKeyHex else { return [peerID] }
        let noiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        guard let noiseKey, noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            return [peerID]
        }
        let stablePeerID = PeerID(hexData: noiseKey)
        var aliases = [stablePeerID, peerID.isShort ? peerID : stablePeerID.toShort()]
        if let pubkey = accountPubkey?.lowercased() {
            let accountPeerID = PeerID(nostr_: pubkey)
            if context.nostrKeyMapping[accountPeerID]?.lowercased() == pubkey,
               NostrPeerInteropStore.shared.accountDMMode(
                   for: accountPeerID, mappedPubkey: pubkey, geohash: context.geohashForGeoDM(accountPeerID)
               ) != nil {
                aliases.append(accountPeerID)
            }
        }
        return aliases
    }

    /// Keeps a connected account DM on its short routing ID and an offline DM
    /// on its stable Noise-key ID, folding the other authenticated alias into
    /// it and handing an open sheet across without closing it. The mesh caller
    /// keeps sender IDs because a short ID can resolve a fingerprint for
    /// block and verification when its Noise-key ID does not.
    @discardableResult
    func consolidateAccountConversationAliases(
        for peerID: PeerID,
        accountPubkey: String? = nil,
        rewritingSenderPeerIDs: Bool = true
    ) -> PeerID {
        guard let context else { return peerID }
        let aliases = accountConversationAliases(for: peerID, accountPubkey: accountPubkey)
        guard aliases.count > 1 else { return peerID }

        let stablePeerID = aliases.first(where: { $0.noiseKey != nil }) ?? peerID
        let shortPeerID = stablePeerID.toShort()
        let targetPeerID = context.isPeerConnected(shortPeerID) ? shortPeerID : stablePeerID
        let sourcePeerIDs = aliases.filter { $0 != targetPeerID }

        for sourcePeerID in sourcePeerIDs {
            context.migrateAccountConversation(
                from: sourcePeerID,
                to: targetPeerID,
                rewritingSenderPeerIDs: rewritingSenderPeerIDs
            )
        }
        context.handOffSelectedPrivateChat(from: sourcePeerIDs, to: targetPeerID)
        return targetPeerID
    }

    /// Media uploads can finish after a DM has handed off to its other routing
    /// ID, even if the user has since closed that chat. Keep the local echo and
    /// send on the active alias conversation.
    private func outboundConversationPeer(for requested: PeerID) -> PeerID {
        guard let context, requested.prefix == .empty, requested.isShort || requested.isNoiseKeyHex else { return requested }
        if let selected = context.selectedPrivateChatPeer,
           selected != requested,
           selected.prefix == .empty,
           selected.isShort != requested.isShort,
           selected.toShort() == requested.toShort() {
            return selected
        }
        if context.privateMessages(for: requested).isEmpty {
            let shortID = requested.toShort()
            let alias: PeerID?
            if requested.isShort {
                alias = PeerID(hexData: context.noisePublicKey(for: requested))
                    ?? context.offlineStablePeerID(for: requested)
            } else {
                alias = shortID
            }
            if let alias, alias.prefix == .empty, alias != requested, alias.toShort() == shortID,
               !context.privateMessages(for: alias).isEmpty {
                return alias
            }
        }
        return requested
    }

    func sendPrivateMessage(_ content: String, to requestedPeerID: PeerID) {
        guard !content.isEmpty, let context else { return }
        let peerID = outboundConversationPeer(for: requestedPeerID)

        if context.isPeerBlocked(peerID) || (peerID != requestedPeerID && context.isPeerBlocked(requestedPeerID)) {
            let nickname = context.peerNickname(for: peerID) ?? "anon"
            context.addLocalPrivateSystemMessage(
                String(
                    format: String(localized: "system.dm.blocked_recipient", comment: "System message when attempting to message a blocked person"),
                    locale: .current,
                    nickname
                ),
                to: peerID
            )
            return
        }

        if peerID.isGeoDM {
            let mappedPubkey = context.nostrKeyMapping[peerID]
            if NostrPeerInteropStore.shared.accountDMMode(
                for: peerID, mappedPubkey: mappedPubkey, geohash: context.geohashForGeoDM(peerID)
            ) == nil {
                sendGeohashDM(content, to: peerID)
                return
            }
            if let recipientHex = mappedPubkey,
               context.isNostrBlocked(pubkeyHexLowercased: recipientHex.lowercased()) {
                context.addLocalPrivateSystemMessage(
                    String(localized: "system.dm.blocked_generic", comment: "System message when sending fails because the person is blocked"),
                    to: peerID
                )
                return
            }
        }

        // Resolve the favorite behind this conversation. It may be keyed by
        // the full 64-hex noise-key ID (offline favorite row) or the short
        // 16-hex mesh ID — the raw hex bytes of a short ID are a routing ID,
        // never a noise key, so they must not be used as a favorites key.
        let noiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        let isConnected = context.isPeerConnected(peerID)
        let isReachable = context.isPeerReachable(peerID)
        let favoriteStatus = noiseKey.flatMap { context.favoriteRelationship(forNoiseKey: $0) }
            ?? context.favoriteRelationship(forPeerID: peerID)
        let isMutualFavorite = favoriteStatus?.isMutual ?? false
        let hasNostrKey = favoriteStatus?.peerNostrPublicKey != nil

        // "anon" matches the app's default-nickname convention; "user" is
        // banned copy.
        let recipientNickname = context.peerNickname(for: peerID)
            ?? favoriteStatus?.peerNickname
            ?? "anon"

        let messageID = UUID().uuidString
        let hasNostrPath = (isMutualFavorite && hasNostrKey) || context.hasDirectNostrRoute(for: peerID)
        let status = initialDeliveryStatus(for: content, allowsExtendedNostrMedia: hasNostrPath)
        let message = BitchatMessage(
            id: messageID,
            sender: context.nickname,
            content: content,
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: recipientNickname,
            senderPeerID: context.myPeerID,
            mentions: nil,
            deliveryStatus: status
        )

        context.appendPrivateMessage(message, to: peerID)
        guard status == .sending else { return }

        // Always hand the message to the router — it owns delivery. A live
        // link sends now; an unreachable peer gets the retained-outbox path
        // (resend on reconnect, courier deposits, bridge drops). Pre-judging
        // reachability here used to mark the message failed without ever
        // routing it, silently bypassing all of that (field-found: DMs
        // composed after a peer's reachability window lapsed were dead on
        // arrival while identical DMs sent a minute earlier delivered).
        context.routePrivateMessage(
            content,
            to: peerID,
            recipientNickname: recipientNickname,
            messageID: messageID
        )
        let requiresNostrTransport = !PrivateMessagePacket.contentFitsOnWire(content)
        if (!requiresNostrTransport && (isConnected || isReachable) && context.confirmsMeshSendImmediately(to: peerID))
            || (!context.usesConfirmedNostrPrivateSend && hasNostrPath && context.isNostrRelayConnected) {
            context.setPrivateDeliveryStatus(.sent, forMessageID: messageID, peerID: peerID)
        }
        // If we are chatting live over BLE (direct or multi-hop) and bilateral
        // route exchange consent exists, silently share our signed Nostr route
        // over Noise so subsequent DMs keep flowing over Nostr outside radio range.
        maybeExchangeNostrRouteOverNoise(with: peerID)
        // Otherwise the message stays "sending"; router callbacks move it to
        // sent (on NIP-01 OK), carried (📦) when a courier/bridge copy ships,
        // delivered/read on acks, or failed when the outbox TTL expires.
    }

    func sendPrivateEmote(_ wireContent: String, localEcho: String, to requestedPeerID: PeerID) {
        guard !wireContent.isEmpty, let context else { return }
        let peerID = outboundConversationPeer(for: requestedPeerID)

        if context.isPeerBlocked(peerID) || (peerID != requestedPeerID && context.isPeerBlocked(requestedPeerID)) {
            let nickname = context.peerNickname(for: peerID) ?? "anon"
            context.addLocalPrivateSystemMessage(
                String(
                    format: String(localized: "system.dm.blocked_recipient", comment: "System message when attempting to message a blocked person"),
                    locale: .current,
                    nickname
                ),
                to: peerID
            )
            return
        }

        guard PrivateMessagePacket.contentFitsOnWire(wireContent) else {
            context.addLocalPrivateSystemMessage(
                String(
                    localized: "content.delivery.reason.too_long",
                    defaultValue: "message too long",
                    comment: "Failure reason when a private message exceeds the wire size limit"
                ),
                to: peerID
            )
            return
        }

        if peerID.isGeoDM {
            let mappedPubkey = context.nostrKeyMapping[peerID]
            if NostrPeerInteropStore.shared.accountDMMode(
                for: peerID, mappedPubkey: mappedPubkey, geohash: context.geohashForGeoDM(peerID)
            ) == nil {
                sendGeohashEmote(wireContent, localEcho: localEcho, to: peerID)
                return
            }
            if let recipientHex = mappedPubkey,
               context.isNostrBlocked(pubkeyHexLowercased: recipientHex.lowercased()) {
                context.addLocalPrivateSystemMessage(
                    String(localized: "system.dm.blocked_generic", comment: "System message when sending fails because the person is blocked"),
                    to: peerID
                )
                return
            }
        }

        let noiseKey = peerID.noiseKey ?? context.noisePublicKey(for: peerID)
        let favoriteStatus = noiseKey.flatMap { context.favoriteRelationship(forNoiseKey: $0) }
            ?? context.favoriteRelationship(forPeerID: peerID)
        let recipientNickname = context.peerNickname(for: peerID)
            ?? favoriteStatus?.peerNickname
            ?? context.hybridSenderNickname(for: peerID, noiseKey: noiseKey)
            ?? "anon"

        let messageID = UUID().uuidString
        context.addLocalPrivateSystemMessage(localEcho, to: peerID)
        context.routePrivateMessage(
            wireContent,
            to: peerID,
            recipientNickname: recipientNickname,
            messageID: messageID
        )
        maybeExchangeNostrRouteOverNoise(with: peerID)
    }

    private func sendGeohashEmote(_ wireContent: String, localEcho: String, to peerID: PeerID) {
        guard let context else { return }
        // Only the thread's own geohash signs, never the active channel's.
        guard let geohash = context.geohashForGeoDM(peerID) else {
            context.addLocalPrivateSystemMessage(
                String(localized: "system.location.not_in_channel", comment: "System message when attempting to send without being in a location channel"),
                to: peerID
            )
            return
        }
        guard let recipientHex = context.nostrKeyMapping[peerID] else {
            context.addLocalPrivateSystemMessage(
                String(localized: "content.delivery.reason.unknown_recipient", comment: "Failure reason when the recipient is unknown"),
                to: peerID
            )
            return
        }
        if context.isNostrBlocked(pubkeyHexLowercased: recipientHex) {
            context.addLocalPrivateSystemMessage(
                String(localized: "system.dm.blocked_generic", comment: "System message when sending fails because the person is blocked"),
                to: peerID
            )
            return
        }
        do {
            let identity = try context.deriveNostrIdentity(forGeohash: geohash)
            if recipientHex.lowercased() == identity.publicKeyHex.lowercased() {
                context.addLocalPrivateSystemMessage(
                    String(localized: "content.delivery.reason.self", comment: "Failure reason when attempting to message yourself"),
                    to: peerID
                )
                return
            }
            let messageID = UUID().uuidString
            context.addLocalPrivateSystemMessage(localEcho, to: peerID)
            pendingGeohashDMs.append(PendingGeoDM(
                messageID: messageID,
                peerID: peerID,
                content: wireContent,
                recipientHex: recipientHex,
                geohash: geohash,
                createdAt: Date()
            ))
            if pendingGeohashDMs.count > 100 {
                _ = pendingGeohashDMs.removeFirst()
            }
            flushPendingGeohashDMs()
        } catch {
            context.addLocalPrivateSystemMessage(
                String(localized: "content.delivery.reason.send_error", comment: "Failure reason for a generic send error"),
                to: peerID
            )
        }
    }

    private func initialDeliveryStatus(
        for content: String,
        allowsExtendedNostrMedia: Bool = false
    ) -> DeliveryStatus {
        let fits = PrivateMessagePacket.contentFitsOnWire(content)
            || (allowsExtendedNostrMedia && PrivateMessagePacket.contentFitsOnNostrWire(content))
        guard fits else {
            return .failed(
                reason: String(
                    localized: "content.delivery.reason.too_long",
                    defaultValue: "message too long",
                    comment: "Failure reason when a private message exceeds the wire size limit"
                )
            )
        }
        return .sending
    }

    func sendGeohashDM(_ content: String, to peerID: PeerID) {
        guard let context else { return }
        // Only the thread's own geohash signs. The active channel may belong
        // to another identity: an account thread has no geohash at all.
        guard let geohash = context.geohashForGeoDM(peerID) else {
            // The failure happened inside a geoDM thread — surface it there,
            // not on the public timeline (matches the sibling blocked/unknown
            // errors routed into the thread by #1415).
            context.addLocalPrivateSystemMessage(
                String(localized: "system.location.not_in_channel", comment: "System message when attempting to send without being in a location channel"),
                to: peerID
            )
            return
        }

        let messageID = UUID().uuidString
        let status = initialDeliveryStatus(for: content, allowsExtendedNostrMedia: true)
        let message = BitchatMessage(
            id: messageID,
            sender: context.nickname,
            content: content,
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: context.myPeerID,
            deliveryStatus: status
        )

        context.appendPrivateMessage(message, to: peerID)
        guard status == .sending else { return }

        guard let recipientHex = context.nostrKeyMapping[peerID] else {
            context.setPrivateDeliveryStatus(
                .failed(
                    reason: String(localized: "content.delivery.reason.unknown_recipient", comment: "Failure reason when the recipient is unknown")
                ),
                forMessageID: messageID,
                peerID: peerID
            )
            return
        }

        if context.isNostrBlocked(pubkeyHexLowercased: recipientHex) {
            context.setPrivateDeliveryStatus(
                .failed(
                    reason: String(localized: "content.delivery.reason.blocked", comment: "Failure reason when the user is blocked")
                ),
                forMessageID: messageID,
                peerID: peerID
            )
            context.addLocalPrivateSystemMessage(
                String(localized: "system.dm.blocked_generic", comment: "System message when sending fails because the person is blocked"),
                to: peerID
            )
            return
        }

        do {
            let identity = try context.deriveNostrIdentity(forGeohash: geohash)
            if recipientHex.lowercased() == identity.publicKeyHex.lowercased() {
                context.setPrivateDeliveryStatus(
                    .failed(
                        reason: String(localized: "content.delivery.reason.self", comment: "Failure reason when attempting to message yourself")
                    ),
                    forMessageID: messageID,
                    peerID: peerID
                )
                return
            }

            pendingGeohashDMs.append(PendingGeoDM(
                messageID: messageID,
                peerID: peerID,
                content: content,
                recipientHex: recipientHex,
                geohash: geohash,
                createdAt: Date()
            ))
            if pendingGeohashDMs.count > 100 {
                let evicted = pendingGeohashDMs.removeFirst()
                context.setPrivateDeliveryStatus(
                    .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message")),
                    forMessageID: evicted.messageID,
                    peerID: evicted.peerID
                )
            }
            flushPendingGeohashDMs()
        } catch {
            context.setPrivateDeliveryStatus(
                .failed(
                    reason: String(localized: "content.delivery.reason.send_error", comment: "Failure reason for a generic send error")
                ),
                forMessageID: messageID,
                peerID: peerID
            )
        }
    }

    /// Flushes queued GeoDMs over connected DM relays, advancing `.sending` → `.sent`
    /// only after a relay explicitly confirms NIP-01 `OK`.
    func flushPendingGeohashDMs(now: Date = Date()) {
        flushPendingDeliveryAcks(now: now)
        guard !pendingGeohashDMs.isEmpty, let context else { return }

        pruneBlockedPendingGeohashDMs()
        guard !pendingGeohashDMs.isEmpty else { return }

        // Expire items older than 24 hours.
        var fresh: [PendingGeoDM] = []
        for item in pendingGeohashDMs {
            if now.timeIntervalSince(item.createdAt) > 24 * 60 * 60 {
                context.setPrivateDeliveryStatus(
                    .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message")),
                    forMessageID: item.messageID,
                    peerID: item.peerID
                )
            } else {
                fresh.append(item)
            }
        }
        pendingGeohashDMs = fresh
        cancelGeoDMRetryIfEmpty()

        guard !pendingGeohashDMs.isEmpty, context.isNostrRelayConnected else { return }
        let generation = wipeGeneration
        let geoGeneration = geoDMWipeGeneration
        let snapshot = pendingGeohashDMs

        for item in snapshot {
            guard pendingGeohashDMs.contains(where: { $0.messageID == item.messageID }) else { continue }
            if context.isNostrBlocked(pubkeyHexLowercased: item.recipientHex.lowercased()) {
                pruneBlockedPendingGeohashDMs()
                continue
            }
            guard inFlightGeoDMIDs.insert(item.messageID).inserted else { continue }
            guard let identity = try? context.deriveNostrIdentity(forGeohash: item.geohash) else {
                inFlightGeoDMIDs.remove(item.messageID)
                pendingGeohashDMs.removeAll { $0.messageID == item.messageID }
                cancelGeoDMRetryIfEmpty()
                context.setPrivateDeliveryStatus(
                    .failed(reason: String(localized: "content.delivery.reason.send_error", comment: "Failure reason for a generic send error")),
                    forMessageID: item.messageID,
                    peerID: item.peerID
                )
                continue
            }

            SecureLogger.debug(
                "GeoDM: local send mid=\(item.messageID.prefix(8))… to=\(item.recipientHex.prefix(8))… conv=\(item.peerID)",
                category: .session
            )
            context.sendGeohashPrivateMessageConfirmed(
                item.content,
                toRecipientHex: item.recipientHex,
                from: identity,
                messageID: item.messageID
            ) { [weak self] accepted in
                guard let self,
                      let context = self.context,
                      self.wipeGeneration == generation else { return }
                guard self.geoDMWipeGeneration == geoGeneration else {
                    // Seed rotated while this send was in flight: reconcile an
                    // already-published relay acceptance as `.sent`, or mark
                    // cancelled/fenced/rejected sends `.failed` without retrying
                    // under the new seed.
                    if accepted {
                        context.setPrivateDeliveryStatus(.sent, forMessageID: item.messageID, peerID: item.peerID)
                    } else {
                        context.setPrivateDeliveryStatus(
                            .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message")),
                            forMessageID: item.messageID,
                            peerID: item.peerID
                        )
                    }
                    return
                }
                self.inFlightGeoDMIDs.remove(item.messageID)
                guard let idx = self.pendingGeohashDMs.firstIndex(where: { $0.messageID == item.messageID }) else {
                    return
                }
                if accepted {
                    self.pendingGeohashDMs.remove(at: idx)
                    self.cancelGeoDMRetryIfEmpty()
                    context.setPrivateDeliveryStatus(.sent, forMessageID: item.messageID, peerID: item.peerID)
                } else if context.isNostrBlocked(pubkeyHexLowercased: item.recipientHex.lowercased()) {
                    let blocked = self.pendingGeohashDMs.remove(at: idx)
                    self.cancelGeoDMRetryIfEmpty()
                    context.setPrivateDeliveryStatus(
                        .failed(reason: Self.blockedDeliveryReason()),
                        forMessageID: blocked.messageID,
                        peerID: blocked.peerID
                    )
                } else if context.isNostrRelayConnected {
                    self.pendingGeohashDMs[idx].attempts += 1
                    if self.pendingGeohashDMs[idx].attempts >= 8 {
                        let dropped = self.pendingGeohashDMs.remove(at: idx)
                        self.cancelGeoDMRetryIfEmpty()
                        context.setPrivateDeliveryStatus(
                            .failed(reason: String(localized: "content.delivery.reason.not_delivered", comment: "Failure reason shown when the router gave up delivering a message")),
                            forMessageID: dropped.messageID,
                            peerID: dropped.peerID
                        )
                    } else {
                        self.scheduleGeoDMRetryIfNeeded()
                    }
                }
            }
        }
    }

    private func scheduleGeoDMRetryIfNeeded(delaySeconds: TimeInterval = 15) {
        guard geoDMRetryTask == nil, !pendingGeohashDMs.isEmpty else { return }
        let generation = wipeGeneration
        let geoGeneration = geoDMWipeGeneration
        geoDMRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self,
                  !Task.isCancelled,
                  self.wipeGeneration == generation,
                  self.geoDMWipeGeneration == geoGeneration else { return }
            self.geoDMRetryTask = nil
            self.flushPendingGeohashDMs()
        }
    }
}
