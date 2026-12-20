import BitFoundation
import BitLogger
import Foundation

@MainActor
protocol ChatPrivateMediaDeliveryConfirming: AnyObject {
    func confirmPrivateMediaDelivery(_ messageID: String)
}

extension ChatViewModel: ChatPrivateMediaDeliveryConfirming {}

private extension ChatPrivateConversationContext {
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
    private weak var context: (any ChatPrivateConversationContext)?

    // Outbox retries re-wrap the same message in fresh gift-wrap events, so
    // relay-level event-ID dedup can't catch them; track inbound Nostr DM
    // message IDs per receiving identity so each copy past the first costs
    // one (already-deduped) ack check and nothing else.
    private static let seenInboundGeoDMCap = 512
    private var seenInboundGeoDMs = BoundedCache<NostrInboundDMKey, Void>(capacity: seenInboundGeoDMCap)

    private struct PendingGeoDM {
        let messageID: String
        let peerID: PeerID
        let content: String
        let recipientHex: String
        let geohash: String
        let createdAt: Date
        var attempts: Int = 0
    }
    private struct PendingDeliveryAck {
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
    private static let pendingDeliveryAckCap = 256
    private var pendingGeohashDMs: [PendingGeoDM] = []
    private var pendingDeliveryAcks: [PendingDeliveryAck] = []
    private var inFlightGeoDMIDs: Set<String> = []
    private var geoDMRetryTask: Task<Void, Never>?
    private var wipeGeneration: UInt64 = 0
    /// Noise keys to which we already sent our signed `nostrRouteExchange`
    /// this session, preventing repeated sends on every message.
    private var sentNostrRouteExchanges: Set<Data> = []
    private var routeRefreshPeers: Set<Data> = []
    private var lastRouteRefreshReply: [Data: Date] = [:]
    private static let routeRefreshRequest = ":route-refresh-v1"
    private static let routeRefreshReplyInterval: TimeInterval = 10

    private struct InboundFavoriteControlTracker {
        static let keychainService = FavoriteControlID.Generator.keychainService
        static let storageKey = "chat.bitchat.favorites.inboundControls.v1"
        private static let capacity = 256
        private static let maxWritersPerPeer = 8

        private struct PersistedState: Codable {
            struct WriterWatermark: Codable {
                let writerID: String
                let millis: UInt64
                let seq: UInt64
            }
            struct PeerWatermarkEntry: Codable {
                let peerTag: String
                let writers: [WriterWatermark]
            }
            let recipientNoiseFingerprint: String
            let seenTags: [String]
            let peerWatermarks: [PeerWatermarkEntry]
        }

        private var loadedRecipientFingerprint: String?
        private var hasLoadedFromKeychain = false
        private var loadUnavailable = false
        private var seenTags: [String] = []
        private var seenTagSet: Set<String> = []
        private var peerWatermarkOrder: [String] = []
        private var writerWatermarksByPeerTag: [String: [PersistedState.WriterWatermark]] = [:]

        static func peerWatermarkTag(myNoiseKey: Data, peerNoiseKey: Data) -> String {
            var preimage = Data("bitchat.fav-watermark.v1:".utf8)
            preimage.append(myNoiseKey)
            preimage.append(0x3A)
            preimage.append(peerNoiseKey)
            return preimage.sha256Fingerprint()
        }

        static func controlDedupTag(myNoiseKey: Data, peerNoiseKey: Data, messageID: String) -> String {
            var preimage = Data("bitchat.fav-dedup.v1:".utf8)
            preimage.append(myNoiseKey)
            preimage.append(0x3A)
            preimage.append(peerNoiseKey)
            preimage.append(0x3A)
            preimage.append(Data(messageID.utf8))
            return preimage.sha256Fingerprint()
        }

        mutating func ensureLoaded(recipientNoiseFingerprint: String, keychain: KeychainManagerProtocol?) {
            if let loaded = loadedRecipientFingerprint, loaded != recipientNoiseFingerprint {
                clearInMemory()
                hasLoadedFromKeychain = false
                loadUnavailable = false
            }
            loadedRecipientFingerprint = recipientNoiseFingerprint
            guard !hasLoadedFromKeychain, let keychain else { return }

            switch keychain.loadWithResult(key: Self.storageKey, service: Self.keychainService) {
            case .success(let data):
                let hadDeferredInMemoryMutations = !seenTags.isEmpty || !writerWatermarksByPeerTag.isEmpty
                loadUnavailable = false
                hasLoadedFromKeychain = true
                guard let persisted = try? JSONDecoder().decode(PersistedState.self, from: data),
                      persisted.recipientNoiseFingerprint == recipientNoiseFingerprint else {
                    if hadDeferredInMemoryMutations {
                        persistIfAvailable(recipientNoiseFingerprint: recipientNoiseFingerprint, keychain: keychain)
                    }
                    return
                }
                let deferredSeen = seenTags
                let deferredPeerOrder = peerWatermarkOrder
                let deferredWritersByPeer = writerWatermarksByPeerTag
                clearInMemory()
                loadedRecipientFingerprint = recipientNoiseFingerprint
                hasLoadedFromKeychain = true
                for tag in persisted.seenTags {
                    insertSeenTag(tag)
                }
                for peerEntry in persisted.peerWatermarks {
                    for writer in peerEntry.writers {
                        _ = upsertWatermark(
                            FavoriteControlID.OrderKey(millis: writer.millis, seq: writer.seq),
                            writerID: writer.writerID,
                            forPeerTag: peerEntry.peerTag
                        )
                    }
                }
                for tag in deferredSeen {
                    insertSeenTag(tag)
                }
                for peerTag in deferredPeerOrder {
                    if let writers = deferredWritersByPeer[peerTag] {
                        for writer in writers {
                            _ = upsertWatermark(
                                FavoriteControlID.OrderKey(millis: writer.millis, seq: writer.seq),
                                writerID: writer.writerID,
                                forPeerTag: peerTag
                            )
                        }
                    }
                }
                if hadDeferredInMemoryMutations {
                    persistIfAvailable(recipientNoiseFingerprint: recipientNoiseFingerprint, keychain: keychain)
                }
            case .itemNotFound:
                loadUnavailable = false
                hasLoadedFromKeychain = true
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                loadUnavailable = true
            }
        }

        func containsSeenTag(_ tag: String) -> Bool {
            seenTagSet.contains(tag)
        }

        func watermark(forPeerTag peerTag: String, writerID: String) -> FavoriteControlID.OrderKey? {
            guard let writers = writerWatermarksByPeerTag[peerTag],
                  let match = writers.first(where: { $0.writerID == writerID }) else {
                return nil
            }
            return FavoriteControlID.OrderKey(millis: match.millis, seq: match.seq)
        }

        mutating func recordAccepted(
            dedupTag: String?,
            peerTag: String,
            parsedControl: FavoriteControlID.ParsedControl?,
            recipientNoiseFingerprint: String,
            keychain: KeychainManagerProtocol?
        ) {
            var didMutate = false
            if let dedupTag, !seenTagSet.contains(dedupTag) {
                insertSeenTag(dedupTag)
                didMutate = true
            }
            if let parsedControl {
                if upsertWatermark(parsedControl.order, writerID: parsedControl.writerID, forPeerTag: peerTag) {
                    didMutate = true
                }
                for causal in parsedControl.causalPeers {
                    let causalOrder = FavoriteControlID.OrderKey(millis: causal.millis, seq: causal.seq)
                    if upsertWatermark(causalOrder, writerID: causal.writerID, forPeerTag: peerTag) {
                        didMutate = true
                    }
                }
            }
            if didMutate {
                persistIfAvailable(recipientNoiseFingerprint: recipientNoiseFingerprint, keychain: keychain)
            }
        }

        mutating func resetForPanic(keychain: KeychainManagerProtocol?) {
            clearInMemory()
            loadedRecipientFingerprint = nil
            hasLoadedFromKeychain = false
            loadUnavailable = false
            keychain?.delete(key: Self.storageKey, service: Self.keychainService)
        }

        private mutating func clearInMemory() {
            seenTags.removeAll()
            seenTagSet.removeAll()
            peerWatermarkOrder.removeAll()
            writerWatermarksByPeerTag.removeAll()
        }

        private mutating func insertSeenTag(_ tag: String) {
            guard !seenTagSet.contains(tag) else { return }
            if seenTags.count >= Self.capacity {
                let evicted = seenTags.removeFirst()
                seenTagSet.remove(evicted)
            }
            seenTags.append(tag)
            seenTagSet.insert(tag)
        }

        @discardableResult
        private mutating func upsertWatermark(
            _ order: FavoriteControlID.OrderKey,
            writerID: String,
            forPeerTag peerTag: String
        ) -> Bool {
            guard FavoriteControlID.isValidWriterID(Substring(writerID)),
                  order.millis > 0,
                  order.seq > 0 else {
                return false
            }
            if var writers = writerWatermarksByPeerTag[peerTag] {
                if let idx = writers.firstIndex(where: { $0.writerID == writerID }) {
                    let existing = FavoriteControlID.OrderKey(
                        millis: writers[idx].millis,
                        seq: writers[idx].seq
                    )
                    guard order > existing else { return false }
                    writers.remove(at: idx)
                    writers.append(.init(writerID: writerID, millis: order.millis, seq: order.seq))
                } else {
                    if writers.count >= Self.maxWritersPerPeer {
                        writers.removeFirst()
                    }
                    writers.append(.init(writerID: writerID, millis: order.millis, seq: order.seq))
                }
                writerWatermarksByPeerTag[peerTag] = writers
                if let peerIdx = peerWatermarkOrder.firstIndex(of: peerTag) {
                    peerWatermarkOrder.remove(at: peerIdx)
                }
                peerWatermarkOrder.append(peerTag)
                return true
            }
            if peerWatermarkOrder.count >= Self.capacity {
                let evicted = peerWatermarkOrder.removeFirst()
                writerWatermarksByPeerTag.removeValue(forKey: evicted)
            }
            peerWatermarkOrder.append(peerTag)
            writerWatermarksByPeerTag[peerTag] = [
                .init(writerID: writerID, millis: order.millis, seq: order.seq)
            ]
            return true
        }

        private func persistIfAvailable(recipientNoiseFingerprint: String, keychain: KeychainManagerProtocol?) {
            guard let keychain, !loadUnavailable else { return }
            let entries = peerWatermarkOrder.compactMap { peerTag -> PersistedState.PeerWatermarkEntry? in
                guard let writers = writerWatermarksByPeerTag[peerTag], !writers.isEmpty else { return nil }
                return PersistedState.PeerWatermarkEntry(peerTag: peerTag, writers: writers)
            }
            let state = PersistedState(
                recipientNoiseFingerprint: recipientNoiseFingerprint,
                seenTags: seenTags,
                peerWatermarks: entries
            )
            if let encoded = try? JSONEncoder().encode(state) {
                keychain.save(
                    key: Self.storageKey,
                    data: encoded,
                    service: Self.keychainService,
                    accessible: nil
                )
            }
        }
    }
    private var inboundFavoriteControls = InboundFavoriteControlTracker()
    private let keychain: KeychainManagerProtocol?

    init(context: any ChatPrivateConversationContext, keychain: KeychainManagerProtocol? = nil) {
        self.context = context
        self.keychain = keychain
    }

    deinit {
        geoDMRetryTask?.cancel()
    }

    func resetForPanic() {
        wipeGeneration &+= 1
        geoDMRetryTask?.cancel()
        geoDMRetryTask = nil
        pendingGeohashDMs.removeAll()
        pendingDeliveryAcks.removeAll()
        inFlightGeoDMIDs.removeAll()
        sentNostrRouteExchanges.removeAll()
        routeRefreshPeers.removeAll()
        lastRouteRefreshReply.removeAll()
        seenInboundGeoDMs.removeAll()
        inboundFavoriteControls.resetForPanic(keychain: keychain)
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
    private func markInboundGeoDMSeen(_ messageId: String, recipientPubkeyHex: String) -> Bool {
        seenInboundGeoDMs.set(
            NostrInboundDMKey(messageID: messageId, recipientPubkeyHex: recipientPubkeyHex),
            value: (),
            refreshOrder: false
        )
    }

    /// Join the routing ID and Noise key. A virtual account conversation can
    /// join them once the full, authenticated Nostr sender is bound to this
    /// Noise key. Conversations using a location identity stay separate.
    private func accountConversationAliases(for peerID: PeerID, accountPubkey: String? = nil) -> [PeerID] {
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
                guard let self, let context = self.context, self.wipeGeneration == generation else { return }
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
        geoDMRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled, self.wipeGeneration == generation else { return }
            self.geoDMRetryTask = nil
            self.flushPendingGeohashDMs()
        }
    }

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
            let peerNickname = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: conversationPeerID)
            let message = BitchatMessage(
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
            context.appendPrivateMessage(message, to: conversationPeerID)
            return
        }

        let senderName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)
        let message = processActionMessage(
            BitchatMessage(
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
        )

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
        let senderName = resolvedNostrSenderName(senderPubkey: senderPubkey, convKey: convKey)

        // Favorite notifications ride the PM channel over account Nostr DMs;
        // never let geohash DMs mutate favorite or identity state, and never
        // emit a redundant kind-1059 DELIVERED ACK for favorite control frames.
        let trimmed = pm.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isGeohashDM, NotificationServiceProcessor.isFavoriteControlContent(trimmed) {
            guard isFirstSeen else { return }
            let myNoise = context.myNoisePublicKey()
            let resolvedPeerNoise = convKey.noiseKey
                ?? context.noisePublicKey(for: convKey)
                ?? context.favoriteNoiseKey(forNostrPubkey: senderPubkey)
            if (trimmed == "[FAVORITED]" || trimmed == "[UNFAVORITED]"),
               senderPubkey.lowercased() == id.publicKeyHex.lowercased(),
               (resolvedPeerNoise == nil || resolvedPeerNoise == myNoise) {
                let noiseFingerprint = myNoise.count == FavoritesPersistenceService.expectedNoiseKeyLength
                    ? myNoise.sha256Fingerprint()
                    : nil
                FavoriteControlID.live.observeControlID(
                    messageId,
                    keychain: keychain,
                    senderNostrPubkeyHex: id.publicKeyHex,
                    senderNoiseFingerprint: noiseFingerprint
                )
                return
            }
            handleFavoriteNotification(
                trimmed,
                from: convKey,
                senderNickname: senderName,
                senderNostrPubkeyHex: senderPubkey,
                isGeohashDM: false,
                messageID: messageId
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
                if context.isNostrOutboundAllowed {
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

        let message = processActionMessage(
            BitchatMessage(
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
        )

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

        if isViewing {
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
        guard let context else { return (convKey, false) }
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

        let senderName = resolvedNostrSenderName(senderPubkey: normalizedSender, convKey: conversationPeerID)
        let message = processActionMessage(
            BitchatMessage(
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
        )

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

    private func resolvedNostrSenderName(senderPubkey: String, convKey: PeerID) -> String {
        guard let context else { return "anon#\(senderPubkey.suffix(4))" }
        if let noiseKey = convKey.noiseKey,
           let favoriteNickname = context.favoriteRelationship(forNoiseKey: noiseKey)?.peerNickname,
           !favoriteNickname.isEmpty {
            return favoriteNickname
        }
        if !convKey.isGeoDM,
           let hybridNick = context.hybridSenderNickname(for: convKey, noiseKey: convKey.noiseKey),
           !hybridNick.isEmpty {
            return hybridNick
        }
        return context.displayNameForNostrPubkey(senderPubkey)
    }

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
        } else if clearedRetainedMessage {
            context.confirmPrivateMediaDelivery(messageID)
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
        guard context.isNostrOutboundAllowed else {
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
        context.sendGeohashDeliveryAck(for: messageId, toRecipientHex: senderPubKey, from: id)
    }

    private func hasDeferredDeliveryAck(for key: NostrInboundDMKey) -> Bool {
        pendingDeliveryAcks.contains { $0.key == key }
    }

    private func queueDeferredDeliveryAck(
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

    private func flushPendingDeliveryAcks(now: Date = Date()) {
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
    /// already handled that read.
    func sendReadReceiptIfNeeded(to messageId: String, senderPubKey: String, from id: NostrIdentity, in peerID: PeerID) {
        guard let context,
              context.isNostrOutboundAllowed,
              context.markReadReceiptSent(messageId, in: peerID) else { return }
        context.sendGeohashReadReceipt(messageId, toRecipientHex: senderPubKey, from: id)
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
            handleFavoriteNotification(
                trimmed,
                from: senderPeerID,
                senderNickname: message.sender,
                messageID: message.id
            )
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

        let originalSender = message.sender
        let processedMessage = processActionMessage(message)

        addMessageToPrivateChatsIfNeeded(processedMessage, targetPeerID: peerID)
        PushNotificationExtensionBridge.recordSeenEventIDs([processedMessage.id])

        let isViewing = context.isAppActive && context.selectedPrivateChatPeer == peerID
        if isViewing {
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
        } else {
            context.markPrivateChatUnread(peerID, firstUnreadMessageID: processedMessage.id)
            let isReactionOff = MessageInteractionCodec.isReactionToggleOff(
                content: message.content,
                matchingActor: { $0.senderPeerID != context.myPeerID && $0.sender != context.nickname },
                in: context.privateMessages(for: peerID)
            )
            if !isReactionOff {
                let isCatchUp = Date().timeIntervalSince(processedMessage.timestamp) > TransportConfig.notificationCatchUpThresholdSeconds
                context.notifyPrivateMessage(
                    from: originalSender,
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
                  nostrIdentity: myNostrIdentity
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
        isGeohashDM: Bool = false,
        messageID: String? = nil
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
                    senderNostrPubkeyHex: senderNostrPubkeyHex,
                    messageID: messageID
                )
            }
            return
        }
        applyFavoriteNotification(
            content,
            from: peerID,
            senderNickname: senderNickname,
            senderNostrPubkeyHex: senderNostrPubkeyHex,
            messageID: messageID
        )
    }

    private func applyFavoriteNotification(
        _ content: String,
        from peerID: PeerID,
        senderNickname: String,
        senderNostrPubkeyHex: String?,
        messageID: String?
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
        var pendingVerifiedInvite: FriendInvite?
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
            // A stored npub for this Noise key changes only over a Noise session.
            if context.storedNostrPubkeyDiffers(
                forNoiseKey: verifiedInvite.noisePublicKey,
                from: verifiedInvite.nostrNpub
            ) {
                SecureLogger.warning("🚫 Rejecting invite acceptance with a different npub for a known Noise key", category: .security)
                return
            }
            pendingVerifiedInvite = verifiedInvite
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

        let recipientNoiseFingerprint = myNoiseKey.sha256Fingerprint()
        inboundFavoriteControls.ensureLoaded(
            recipientNoiseFingerprint: recipientNoiseFingerprint,
            keychain: keychain
        )
        let peerWatermarkTag = InboundFavoriteControlTracker.peerWatermarkTag(
            myNoiseKey: myNoiseKey,
            peerNoiseKey: finalNoiseKey
        )

        let dedupTag: String?
        if let trimmedID = messageID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedID.isEmpty {
            let tag = InboundFavoriteControlTracker.controlDedupTag(
                myNoiseKey: myNoiseKey,
                peerNoiseKey: finalNoiseKey,
                messageID: trimmedID
            )
            if inboundFavoriteControls.containsSeenTag(tag) {
                SecureLogger.debug(
                    "🔁 Dropping duplicate favorite notification mid=\(trimmedID.prefix(8))… from \(peerID.id.prefix(8))…",
                    category: .session
                )
                return
            }
            dedupTag = tag
        } else {
            dedupTag = nil
        }

        // Order strictly per writer stream (`fc1:<writerID>:<millis>:<seq>:<uuid>[:<causal>]`)
        // so clock skew across linked Mac/iPhone installs never blocks a sibling
        // device's newer toggle, while causal watermarks propagated across linked
        // writers still reject superseded controls arriving out of order.
        let parsedControl = messageID.flatMap(FavoriteControlID.parse)
        if let parsed = parsedControl,
           let lastOrder = inboundFavoriteControls.watermark(
               forPeerTag: peerWatermarkTag,
               writerID: parsed.writerID
           ),
           parsed.order <= lastOrder {
            SecureLogger.debug(
                "🕰️ Dropping stale out-of-order favorite notification (\(parsed.order.millis):\(parsed.order.seq) <= \(lastOrder.millis):\(lastOrder.seq)) from \(peerID.id.prefix(8))…",
                category: .session
            )
            return
        }

        if let pendingVerifiedInvite {
            context.registerVerifiedFriendInviteIdentity(pendingVerifiedInvite)
        }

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

        inboundFavoriteControls.recordAccepted(
            dedupTag: dedupTag,
            peerTag: peerWatermarkTag,
            parsedControl: parsedControl,
            recipientNoiseFingerprint: recipientNoiseFingerprint,
            keychain: keychain
        )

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
