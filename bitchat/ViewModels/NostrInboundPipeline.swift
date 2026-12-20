import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `NostrInboundPipeline` needs from its owner.
///
/// Split out of `ChatNostrContext`: member names are shared with the sibling
/// component contexts so `ChatViewModel` provides a single witness for each.
@MainActor
protocol NostrInboundPipelineContext: AnyObject, Sendable {
    var currentGeohash: String? { get }

    // MARK: Event dedup
    func hasProcessedNostrEvent(_ eventID: String) -> Bool
    var isNostrEventPreloadSettled: Bool { get }
    func waitForNostrEventPreload() async
    func waitForGroupRoster() async -> Bool
    func recordProcessedNostrEvent(_ eventID: String)
    func recordProcessedEphemeralNostrEvent(_ eventID: String)

    // MARK: Nostr identity & blocking
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity
    func currentNostrIdentity() -> NostrIdentity?
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String

    // MARK: Favorites & hybrid route bridge
    /// Fast reverse lookup from a Nostr pubkey (hex or npub) to a favorite's
    /// Noise static key.
    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data?
    /// Fallback reverse lookup for mutual-DM learned routes or shared private
    /// group members when the sender is not in `FavoritesPersistenceService`.
    func hybridAccountDMConversationKey(forNostrPubkey nostrPubkey: String) -> PeerID?

    // MARK: Presence & key mapping
    func setGeoNickname(_ nickname: String, forPubkey pubkeyHex: String)
    /// Records the Nostr pubkey behind a (possibly virtual) peer ID.
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID)
    /// Binds a GeoDM conversation key to the geohash whose derived identity owns it.
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID)
    /// `seenAt` is the event's own timestamp, so replayed history doesn't
    /// count its authors as present. Returns whether the activity counted.
    @discardableResult
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool

    // MARK: Inbound public messages
    func applyGeohashReaction(_ reaction: NostrProtocol.GeohashChatReaction, isSelf: Bool)
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool
    func checkForMentions(_ message: BitchatMessage)
    func sendHapticFeedback(for message: BitchatMessage)
    func parseMentions(from content: String) -> [String]

    // MARK: Inbound private (DM) payloads
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date
    )
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isGeohashDM: Bool
    )
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isGeohashDM: Bool,
        giftWrapID: String?
    )
    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID)
    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID)
    func handleNostrGroupInvite(_ payload: Data, from senderPeerID: PeerID)
    func handleNostrGroupKeyUpdate(_ payload: Data, from senderPeerID: PeerID)
    func handleNostrGroupMessage(_ payload: Data, timestamp: Date) -> Bool
    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool
    )
    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool,
        giftWrapID: String?
    )
    func noteAuthenticatedSiblingSelfCopyReceived()
}

extension NostrInboundPipelineContext {
    func applyGeohashReaction(_ reaction: NostrProtocol.GeohashChatReaction, isSelf: Bool) {}

    /// The app may have learned a verified Noise binding since the notification
    /// extension took its snapshot. Resolve the account sender at delivery time.
    func accountDMConversationKey(for pubkey: String, fallback: PeerID? = nil) -> PeerID {
        if let noiseKey = favoriteNoiseKey(forNostrPubkey: pubkey) {
            return PeerID(hexData: noiseKey)
        }
        return hybridAccountDMConversationKey(forNostrPubkey: pubkey) ?? fallback ?? PeerID(nostr_: pubkey)
    }

    func noteAuthenticatedSiblingSelfCopyReceived() {}
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {}
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isGeohashDM _: Bool
    ) {
        handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: id,
            messageTimestamp: messageTimestamp
        )
    }

    var isNostrEventPreloadSettled: Bool { true }
    func waitForNostrEventPreload() async {}
    func waitForGroupRoster() async -> Bool { true }
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isGeohashDM: Bool,
        giftWrapID _: String?
    ) {
        handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: id,
            messageTimestamp: messageTimestamp,
            isGeohashDM: isGeohashDM
        )
    }

    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool,
        giftWrapID _: String?
    ) {
        handleStandardNIP17Message(
            messageID: messageID,
            content: content,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: id,
            messageTimestamp: messageTimestamp,
            isSelfCopy: isSelfCopy
        )
    }
    func handleNostrGroupInvite(_ payload: Data, from senderPeerID: PeerID) {}
    func handleNostrGroupKeyUpdate(_ payload: Data, from senderPeerID: PeerID) {}
    func handleNostrGroupMessage(_ payload: Data, timestamp: Date) -> Bool { true }
    func hybridAccountDMConversationKey(forNostrPubkey nostrPubkey: String) -> PeerID? { nil }
    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool
    ) {
        let boundedContent = PrivateMessagePacket.contentFitsOnNostrWire(content)
            ? content
            : String(content.prefix(PrivateMessagePacket.maxContentUTF8Bytes))
        let allowExtended = PrivateMessagePacket.allowsExtendedEncodingOverNostr(boundedContent)
        guard !isSelfCopy,
              let packetData = PrivateMessagePacket(messageID: messageID, content: boundedContent)
                .encode(allowExtendedContent: allowExtended) else {
            return
        }
        handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: packetData),
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: id,
            messageTimestamp: messageTimestamp,
            isGeohashDM: false
        )
    }
}

extension ConversationStore {
    /// Update the original row, never append a synthetic chat/control message.
    /// A target already accepted into the UI batch will publish on its normal flush.
    func applyGeohashReaction(
        _ reaction: NostrProtocol.GeohashChatReaction,
        isSelf: Bool,
        pending: PublicMessagePipeline? = nil,
        allowSender: () -> Bool
    ) {
        let id = ConversationID.geohash(reaction.geohash)
        let stored = conversationsByID[id]?.message(withID: reaction.targetID)
        guard let target = stored ?? pending?.pendingMessage(withID: reaction.targetID, in: id),
              let author = target.geohashAuthorPubkey,
              reaction.targetAuthor == nil || reaction.targetAuthor == author,
              MessageInteractionCodec.parseReaction(from: target.content) == nil,
              // An unrelated Place Feed event must not use the sender's chat budget.
              allowSender(),
              target.addGeohashReaction(emoji: reaction.emoji, actor: isSelf ? "__me__" : reaction.reactor)
        else { return }
        if stored != nil {
            upsertByID(target, in: id)
        }
    }

    /// A block also takes back the signer's votes on other people's rows.
    func removeGeohashReactions(byActor actor: String, inGeohash geohash: String) {
        let id = ConversationID.geohash(geohash.lowercased())
        for row in conversationsByID[id]?.messages ?? [] where row.removeGeohashReactions(byActor: actor) {
            upsertByID(row, in: id)
        }
    }
}

extension ChatViewModel {
    // `currentGeohash`, the identity/blocking members, key mapping, and the
    // inbound message handlers already have witnesses on `ChatViewModel`.
    // The members below flatten nested service accesses into intent-named calls.

    func applyGeohashReaction(_ reaction: NostrProtocol.GeohashChatReaction, isSelf: Bool) {
        conversations.applyGeohashReaction(reaction, isSelf: isSelf, pending: publicMessagePipeline) {
            allowPublicMessage(senderKey: SpamFilter.nostrSenderKey(pubkeyHex: reaction.reactor), contentKey: nil)
        }
    }

    func hasProcessedNostrEvent(_ eventID: String) -> Bool {
        deduplicationService.hasProcessedNostrEvent(eventID)
    }

    var isNostrEventPreloadSettled: Bool {
        deduplicationService.isNostrEventPreloadSettled
    }

    func waitForNostrEventPreload() async {
        await deduplicationService.waitForNostrEventPreload()
    }

    func waitForGroupRoster() async -> Bool {
        await groupStore.waitForInboundState()
    }

    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? {
        FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: nostrPubkey)
            ?? nostrPeerRouteStore.noisePublicKey(forNostrPubkey: nostrPubkey)
    }

    func hybridAccountDMConversationKey(forNostrPubkey nostrPubkey: String) -> PeerID? {
        guard let normalized = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey) else {
            return nil
        }
        if let noiseKey = nostrPeerRouteStore.noisePublicKey(forNostrPubkey: normalized) {
            return PeerID(hexData: noiseKey)
        }
        // Only attribute inbound 1:1 DMs to a group member when the member's own
        // Ed25519 + BIP-340 Schnorr `SignedNostrBinding` proved ownership of
        // `normalized` AND matches our authenticated `identityManager` signing key
        // for that member — never trust third-party `GroupStatePayload.memberRouting`.
        for (group, member) in groupStore.verifiedMembers(forNostrPubkeyHex: normalized) {
            if let verified = verifiedGroupMemberDirectNostrRoute(for: member, in: group),
               verified.pubkeyHex == normalized {
                return PeerID(hexData: verified.noisePublicKey)
            }
        }
        return nil
    }

    func recordProcessedNostrEvent(_ eventID: String) {
        deduplicationService.recordNostrEvent(eventID, persist: true)
    }

    func recordProcessedEphemeralNostrEvent(_ eventID: String) {
        deduplicationService.recordNostrEvent(eventID, persist: false)
    }

    func setGeoNickname(_ nickname: String, forPubkey pubkeyHex: String) {
        if locationPresenceStore.setNickname(nickname, for: pubkeyHex) {
            participantTracker.noteDisplayNameChanged(pubkeyHex: pubkeyHex)
        }
    }

    @discardableResult
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool {
        participantTracker.recordParticipant(pubkeyHex: pubkeyHex, seenAt: seenAt)
    }

    func handleNostrGroupInvite(_ payload: Data, from senderPeerID: PeerID) {
        groupCoordinator.handleGroupInvitePayload(from: senderPeerID, payload: payload)
    }

    func handleNostrGroupKeyUpdate(_ payload: Data, from senderPeerID: PeerID) {
        groupCoordinator.handleGroupKeyUpdatePayload(from: senderPeerID, payload: payload)
    }

    func handleNostrGroupMessage(_ payload: Data, timestamp: Date) -> Bool {
        groupCoordinator.handleGroupMessagePayload(payload, timestamp: timestamp, viaNostr: true)
    }

    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool,
        giftWrapID: String? = nil
    ) {
        privateConversationCoordinator.handleStandardNIP17Message(
            messageID: messageID,
            content: content,
            senderPubkey: senderPubkey,
            convKey: convKey,
            recipientPubkeyHex: id.publicKeyHex,
            messageTimestamp: messageTimestamp,
            isSelfCopy: isSelfCopy,
            giftWrapID: giftWrapID
        )
    }

    func noteAuthenticatedSiblingSelfCopyReceived() {
        _ = DeviceLinkingService.shared.recordImplicitLinkedDeviceIfNeeded()
        installMultiDeviceSelfCopyPolicy(hasLinkedDevices: { DeviceLinkingService.shared.hasLinkedDevices })
    }
}

/// The inbound Nostr hot path: verified relay events in, chat messages /
/// Noise payloads out. Pure transformation plus dedup — no relay lifecycle.
///
/// Every event arriving here already had its Schnorr signature verified
/// exactly once, off the main actor, by `NostrRelayManager`'s serial inbound
/// pipeline (which records events into its own dedup cache only AFTER
/// verification, so forged copies can't suppress genuine events). This
/// pipeline therefore never re-verifies; it keeps its own event-ID dedup
/// (cheap main-actor lookups) and moves NIP-17 gift-wrap decryption — two
/// ECDH+ChaCha layers — off the main actor with an atomic main-actor
/// check-and-record.
final class NostrInboundPipeline: @unchecked Sendable {
    private weak var context: (any NostrInboundPipelineContext)?
    private let presence: GeoPresenceTracker
    private let peerInteropStore: NostrPeerInteropStore
    private let linkingService: DeviceLinkingService?
    private var geoEventLogCount = 0

    /// Monotonic panic-wipe generation for this pipeline. A panic wipe clears
    /// relay handlers so no NEW events flow, but a detached decrypt task
    /// spawned just BEFORE the wipe — which strongly captures a pre-wipe Nostr
    /// private key and ciphertext — survives it. Spawn sites capture this
    /// value; the task compares it at its main-actor hops and drops its result
    /// (no delivery; the captured identity and plaintext die with the task)
    /// if `invalidateInFlightDecrypts()` bumped it in between.
    @MainActor private(set) var wipeGeneration: UInt64 = 0
    @MainActor private var inFlightGiftWrapIDs: Set<String> = []

    /// Called from `ChatViewModel.panicClearAllData()` so plaintext decrypted
    /// with pre-wipe keys can never land in post-wipe state.
    @MainActor
    func invalidateInFlightDecrypts() {
        wipeGeneration &+= 1
        inFlightGiftWrapIDs.removeAll()
        geoEventLogCount = 0
    }

    init(
        context: any NostrInboundPipelineContext,
        presence: GeoPresenceTracker,
        peerInteropStore: NostrPeerInteropStore = NostrPeerInteropStore(),
        linkingService: DeviceLinkingService? = nil
    ) {
        self.context = context
        self.presence = presence
        self.peerInteropStore = peerInteropStore
        self.linkingService = linkingService
    }

    /// `isHistoryReplay` marks events relays return from storage before EOSE.
    /// Those count as activity at the time they happened, so an hour of
    /// replayed history doesn't make its authors look present; live events
    /// count when they arrive, which keeps senders with skewed clocks visible.
    @MainActor
    func handleNostrEvent(_ event: NostrEvent, isHistoryReplay: Bool = false) {
        guard let context else { return }
        // Cheap rejects (kind, dedup lookup) — duplicates dominate real
        // traffic. The signature was already verified (exactly once, off the
        // main actor) by NostrRelayManager before delivery.
        guard (event.kind == NostrProtocol.EventKind.ephemeralEvent.rawValue
            || event.kind == NostrProtocol.EventKind.geohashPresence.rawValue
            || event.kind == NostrProtocol.EventKind.reaction.rawValue),
              !context.hasProcessedNostrEvent(event.id)
        else {
            return
        }
        context.recordProcessedEphemeralNostrEvent(event.id)

        // Sampled: fires for every geo event and floods dev logs in busy geohashes.
        geoEventLogCount += 1
        if geoEventLogCount == 1 || geoEventLogCount.isMultiple(of: TransportConfig.nostrInboundEventLogInterval) {
            SecureLogger.debug(
                "GeoTeleport: recv #\(geoEventLogCount) pub=\(event.pubkey.prefix(8))… tagCount=\(event.tags.count)",
                category: .nostr
            )
        }

        let lowercasedPubkey = event.pubkey.lowercased()
        if context.isNostrBlocked(pubkeyHexLowercased: lowercasedPubkey) {
            return
        }

        let hasTeleportTag = GeoPresenceTracker.hasTeleportTag(event)

        let isSelf: Bool = {
            if let gh = context.currentGeohash,
               let my = try? context.deriveNostrIdentity(forGeohash: gh) {
                return my.publicKeyHex.lowercased() == lowercasedPubkey
            }
            return false
        }()

        // Stored reactions aren't presence, mentions, chat rows or haptics.
        if event.kind == NostrProtocol.EventKind.reaction.rawValue {
            if let gh = context.currentGeohash,
               let reaction = NostrProtocol.parseGeohashChatReaction(event, geohash: gh) {
                context.applyGeohashReaction(reaction, isSelf: isSelf)
            }
            return
        }

        let eventTime = Date(timeIntervalSince1970: TimeInterval(event.created_at))
        let seenAt = isHistoryReplay ? eventTime : Date()
        if isSelf, Date().timeIntervalSince(eventTime) < 15 {
            context.recordGeoParticipant(pubkeyHex: event.pubkey, seenAt: seenAt)
            return
        }

        // Learn the nickname before recording the sender, so a newcomer
        // enters the roster under their name rather than anon#xxxx.
        if let nickTag = event.tags.first(where: { $0.first == "n" }), nickTag.count >= 2 {
            context.setGeoNickname(nickTag[1].trimmed, forPubkey: event.pubkey)
        }

        context.registerNostrKeyMapping(event.pubkey, for: PeerID(nostr_: event.pubkey))
        context.registerNostrKeyMapping(event.pubkey, for: PeerID(nostr: event.pubkey))
        let countsAsPresence = context.recordGeoParticipant(pubkeyHex: event.pubkey, seenAt: seenAt)

        // Teleport markers describe people present now and are pruned only
        // when the roster changes, so a tag on history too old to count must
        // not mark its absent author.
        if hasTeleportTag, !isSelf, countsAsPresence {
            presence.markPeerTeleported(lowercasedPubkey)
        }

        if event.kind == NostrProtocol.EventKind.geohashPresence.rawValue {
            return
        }

        let senderName = context.displayNameForNostrPubkey(event.pubkey)
        let content = event.content

        if hasTeleportTag, content.trimmed.isEmpty {
            return
        }

        let mentions = content.utf8.contains(UInt8(ascii: "@"))
            ? context.parseMentions(from: content)
            : []
        let message = BitchatMessage(
            id: event.id,
            sender: senderName,
            content: content,
            timestamp: min(eventTime, Date()),
            isRelay: false,
            senderPeerID: PeerID(nostr: event.pubkey),
            mentions: mentions.isEmpty ? nil : mentions,
            geohashAuthorPubkey: lowercasedPubkey
        )

        if context.handlePublicMessage(message), !isHistoryReplay {
            context.checkForMentions(message)
            context.sendHapticFeedback(for: message)
        }
    }

    @MainActor
    func handleGiftWrap(
        _ giftWrap: NostrEvent,
        id: NostrIdentity,
        geohash: String? = nil,
        outerSignatureAlreadyVerified: Bool = false
    ) {
        guard let context else { return }
        // A relay may send a wrap on a subscription it does not match. One
        // that does not address this identity must not mark the event as
        // processed: the identity it does address would then drop it.
        guard NostrProtocol.isGiftWrapAddressed(giftWrap, to: id.publicKeyHex),
              !context.hasProcessedNostrEvent(giftWrap.id),
              inFlightGiftWrapIDs.insert(giftWrap.id).inserted else { return }

        // Capture the wipe generation alongside the per-geohash identity on
        // @MainActor right here — eliminates a redundant pre-decrypt MainActor.run
        // hop while keeping `recordProcessedNostrEvent` gated behind `wipeGeneration`.
        let wipeGeneration = self.wipeGeneration
        let keyCacheGeneration = NostrProtocol.currentSharedKeyCacheGeneration()
        let resolvedGeohash = geohash ?? context.currentGeohash
        let shouldAwaitPreload = !context.isNostrEventPreloadSettled
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.decryptAndDeliverGiftWrap(
                giftWrap,
                recipientIdentity: id,
                isGeohashDM: true,
                geohash: resolvedGeohash,
                wipeGeneration: wipeGeneration,
                keyCacheGeneration: keyCacheGeneration,
                outerSignatureAlreadyVerified: outerSignatureAlreadyVerified,
                shouldAwaitPreload: shouldAwaitPreload
            )
        }
    }

    @MainActor
    func handleNostrMessage(_ giftWrap: NostrEvent, outerSignatureAlreadyVerified: Bool = false) {
        guard let context else { return }
        guard !context.hasProcessedNostrEvent(giftWrap.id),
              inFlightGiftWrapIDs.insert(giftWrap.id).inserted else { return }
        guard let recipientIdentity = context.currentNostrIdentity(),
              NostrProtocol.isGiftWrapAddressed(giftWrap, to: recipientIdentity.publicKeyHex) else {
            inFlightGiftWrapIDs.remove(giftWrap.id)
            return
        }

        let wipeGeneration = self.wipeGeneration
        let keyCacheGeneration = NostrProtocol.currentSharedKeyCacheGeneration()
        let shouldAwaitPreload = !context.isNostrEventPreloadSettled
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.decryptAndDeliverGiftWrap(
                giftWrap,
                recipientIdentity: recipientIdentity,
                isGeohashDM: false,
                geohash: nil,
                wipeGeneration: wipeGeneration,
                keyCacheGeneration: keyCacheGeneration,
                outerSignatureAlreadyVerified: outerSignatureAlreadyVerified,
                shouldAwaitPreload: shouldAwaitPreload
            )
        }
    }

    func processNostrMessage(
        _ giftWrap: NostrEvent,
        outerSignatureAlreadyVerified: Bool = false
    ) async {
        guard let context else { return }
        let needsPreloadWait = await MainActor.run { !context.isNostrEventPreloadSettled }
        if needsPreloadWait {
            await context.waitForNostrEventPreload()
        }
        let preDecrypt: (identity: NostrIdentity, wipeGeneration: UInt64, keyCacheGeneration: UInt64)? = await MainActor.run {
            guard !context.hasProcessedNostrEvent(giftWrap.id),
                  self.inFlightGiftWrapIDs.insert(giftWrap.id).inserted else { return nil }
            guard let identity = context.currentNostrIdentity(),
                  NostrProtocol.isGiftWrapAddressed(giftWrap, to: identity.publicKeyHex) else {
                self.inFlightGiftWrapIDs.remove(giftWrap.id)
                return nil
            }
            return (identity, self.wipeGeneration, NostrProtocol.currentSharedKeyCacheGeneration())
        }
        guard let (recipientIdentity, wipeGeneration, keyCacheGeneration) = preDecrypt else { return }
        await decryptAndDeliverGiftWrap(
            giftWrap,
            recipientIdentity: recipientIdentity,
            isGeohashDM: false,
            geohash: nil,
            wipeGeneration: wipeGeneration,
            keyCacheGeneration: keyCacheGeneration,
            outerSignatureAlreadyVerified: outerSignatureAlreadyVerified
        )
    }

    /// Unified off-main NIP-17 gift-wrap decrypt + BitChat packet decode,
    /// delivering back to `@MainActor` guarded by `wipeGeneration`.
    private func decryptAndDeliverGiftWrap(
        _ giftWrap: NostrEvent,
        recipientIdentity: NostrIdentity,
        isGeohashDM: Bool,
        geohash: String?,
        wipeGeneration: UInt64,
        keyCacheGeneration: UInt64,
        outerSignatureAlreadyVerified: Bool,
        shouldAwaitPreload: Bool = false
    ) async {
        guard let context else { return }
        if shouldAwaitPreload {
            await context.waitForNostrEventPreload()
            let shouldProceed = await MainActor.run {
                guard self.wipeGeneration == wipeGeneration,
                      !context.hasProcessedNostrEvent(giftWrap.id) else {
                    self.inFlightGiftWrapIDs.remove(giftWrap.id)
                    return false
                }
                return true
            }
            guard shouldProceed else { return }
        }

        func finishRecordingIfValid() async -> Bool {
            await MainActor.run {
                self.inFlightGiftWrapIDs.remove(giftWrap.id)
                guard self.wipeGeneration == wipeGeneration else { return false }
                guard !context.hasProcessedNostrEvent(giftWrap.id) else { return false }
                context.recordProcessedNostrEvent(giftWrap.id)
                return true
            }
        }

        let decrypted: NostrProtocol.DecryptedPrivateMessage
        do {
            decrypted = try NostrProtocol.decryptPrivateMessageDetailed(
                giftWrap: giftWrap,
                recipientIdentity: recipientIdentity,
                outerSignatureAlreadyVerified: outerSignatureAlreadyVerified,
                sharedKeyCacheGeneration: keyCacheGeneration
            )
        } catch {
            _ = await finishRecordingIfValid()
            if isGeohashDM {
                SecureLogger.warning("GeoDM: failed decrypt giftWrap id=\(giftWrap.id.prefix(8))…", category: .nostr)
            } else {
                SecureLogger.error("Failed to decrypt Nostr message: \(error)", category: .nostr)
            }
            return
        }

        let content = decrypted.content
        let senderPubkey = decrypted.senderPubkey
        let rumorTimestamp = decrypted.timestamp

        guard Self.isPlausibleRumorTimestamp(rumorTimestamp) else {
            _ = await finishRecordingIfValid()
            let label = isGeohashDM ? "GeoDM: dropping gift-wrap" : "Dropping Nostr DM"
            SecureLogger.warning("\(label) with implausible rumor timestamp id=\(giftWrap.id.prefix(8))…", category: .nostr)
            return
        }

        let messageTimestamp = Date(timeIntervalSince1970: TimeInterval(rumorTimestamp))

        if isGeohashDM {
            SecureLogger.debug(
                "GeoDM: decrypted gift-wrap id=\(giftWrap.id.prefix(16))... from=\(senderPubkey.prefix(8))...",
                category: .nostr
            )
        } else {
            if content.hasPrefix("verify:") {
                _ = await finishRecordingIfValid()
                return
            }
            let isSelfCopyCandidate = senderPubkey.lowercased() == recipientIdentity.publicKeyHex.lowercased()
                && decrypted.firstPeerRecipientPubkey(excluding: recipientIdentity.publicKeyHex) != nil
            if !content.hasPrefix("bitchat1:") || isSelfCopyCandidate {
                // Standard NIP-17 / NIP-44 v2 plaintext DM (from Damus, Amethyst, Primal,
                // or a linked device's NIP-17 self-copy).
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, content.utf8.count <= 16_384 else {
                    _ = await finishRecordingIfValid()
                    return
                }
                let isSelfCopy = senderPubkey.lowercased() == recipientIdentity.publicKeyHex.lowercased()
                let peerPubkey: String
                if isSelfCopy {
                    guard let targetPeer = decrypted.firstPeerRecipientPubkey(excluding: recipientIdentity.publicKeyHex) else {
                        _ = await finishRecordingIfValid()
                        return
                    }
                    peerPubkey = targetPeer
                } else {
                    peerPubkey = senderPubkey.lowercased()
                }

                let messageID: String
                if isSelfCopy, let originalID = decrypted.originalMessageID {
                    messageID = originalID
                } else if decrypted.rumorID.count == 64 {
                    messageID = decrypted.rumorID
                } else {
                    let canonical = try? NostrEvent(
                        from: [
                            "pubkey": senderPubkey,
                            "created_at": rumorTimestamp,
                            "kind": NostrProtocol.EventKind.dm.rawValue,
                            "tags": decrypted.rumorTags,
                            "content": content
                        ]
                    ).withComputedEventId()
                    messageID = canonical?.id
                        ?? Data("nip17:\(senderPubkey):\(rumorTimestamp):\(content)".utf8).sha256Fingerprint()
                }

                await MainActor.run {
                    self.inFlightGiftWrapIDs.remove(giftWrap.id)
                    guard self.wipeGeneration == wipeGeneration,
                          !context.hasProcessedNostrEvent(giftWrap.id) else { return }
                    context.recordProcessedNostrEvent(giftWrap.id)
                    guard !context.isNostrBlocked(pubkeyHexLowercased: peerPubkey) else { return }
                    if isSelfCopy {
                        if let hintedMode = decrypted.selfCopyPeerWireMode,
                           self.peerInteropStore.mode(forPubkeyHex: peerPubkey) == nil {
                            self.peerInteropStore.recordMode(hintedMode, forPubkeyHex: peerPubkey)
                        }
                        _ = self.linkingService?.recordImplicitLinkedDeviceIfNeeded()
                        context.noteAuthenticatedSiblingSelfCopyReceived()
                    } else {
                        self.peerInteropStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerPubkey)
                    }
                    let convKey = context.accountDMConversationKey(for: peerPubkey)
                    context.registerNostrKeyMapping(peerPubkey, for: convKey)
                    context.handleStandardNIP17Message(
                        messageID: messageID,
                        content: content,
                        senderPubkey: senderPubkey,
                        convKey: convKey,
                        id: recipientIdentity,
                        messageTimestamp: messageTimestamp,
                        isSelfCopy: isSelfCopy,
                        giftWrapID: giftWrap.id
                    )
                }
                return
            }
        }

        guard let packet = Self.decodeEmbeddedBitChatPacket(from: content) else {
            _ = await finishRecordingIfValid()
            if !isGeohashDM {
                SecureLogger.error("Failed to decode embedded BitChat packet from Nostr DM", category: .nostr)
            }
            return
        }

        if !isGeohashDM, packet.type == MessageType.groupMessage.rawValue {
            guard await context.waitForGroupRoster() else {
                await MainActor.run { _ = self.inFlightGiftWrapIDs.remove(giftWrap.id) }
                return
            }
            let groupPayload = packet.payload
            await MainActor.run {
                self.inFlightGiftWrapIDs.remove(giftWrap.id)
                guard self.wipeGeneration == wipeGeneration,
                      !context.hasProcessedNostrEvent(giftWrap.id) else { return }
                guard !context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased()) else {
                    context.recordProcessedNostrEvent(giftWrap.id)
                    return
                }
                let mode: NostrPeerWireMode = decrypted.format == .nip44v2 ? .bitchatNIP44v2 : .bitchatLegacyV2
                self.peerInteropStore.recordMode(mode, forPubkeyHex: senderPubkey)
                if context.handleNostrGroupMessage(groupPayload, timestamp: messageTimestamp) {
                    context.recordProcessedNostrEvent(giftWrap.id)
                }
            }
            return
        }

        guard packet.type == MessageType.noiseEncrypted.rawValue,
              let payload = NoisePayload.decode(packet.payload) else {
            _ = await finishRecordingIfValid()
            return
        }

        if !isGeohashDM, payload.type == .groupInvite || payload.type == .groupKeyUpdate {
            guard await context.waitForGroupRoster() else {
                await MainActor.run { _ = self.inFlightGiftWrapIDs.remove(giftWrap.id) }
                return
            }
        }
        await MainActor.run {
            self.inFlightGiftWrapIDs.remove(giftWrap.id)
            // Drop pre-wipe plaintext if a panic wipe landed during the off-main decrypt.
            guard self.wipeGeneration == wipeGeneration,
                  !context.hasProcessedNostrEvent(giftWrap.id) else { return }
            context.recordProcessedNostrEvent(giftWrap.id)

            let convKey: PeerID
            if isGeohashDM {
                // Keyed by geohash and sender, so a location DM never joins
                // the sender's account DM thread or another location's thread.
                guard let geohash else { return }
                convKey = PeerID(nostr_: senderPubkey, geohash: geohash)
                context.registerGeoDMGeohash(geohash, for: convKey)
            } else {
                guard !context.isNostrBlocked(pubkeyHexLowercased: senderPubkey.lowercased()) else { return }
                let mode: NostrPeerWireMode = decrypted.format == .nip44v2 ? .bitchatNIP44v2 : .bitchatLegacyV2
                self.peerInteropStore.recordMode(mode, forPubkeyHex: senderPubkey)
                convKey = context.accountDMConversationKey(for: senderPubkey)
            }
            context.registerNostrKeyMapping(senderPubkey, for: convKey)

            switch payload.type {
            case .privateMessage:
                context.handlePrivateMessage(
                    payload,
                    senderPubkey: senderPubkey,
                    convKey: convKey,
                    id: recipientIdentity,
                    messageTimestamp: messageTimestamp,
                    isGeohashDM: isGeohashDM,
                    giftWrapID: giftWrap.id
                )
            case .delivered:
                context.handleDelivered(payload, senderPubkey: senderPubkey, convKey: convKey)
            case .readReceipt:
                context.handleReadReceipt(payload, senderPubkey: senderPubkey, convKey: convKey)
            case .groupInvite:
                if !isGeohashDM {
                    context.handleNostrGroupInvite(payload.data, from: convKey)
                }
            case .groupKeyUpdate:
                if !isGeohashDM {
                    context.handleNostrGroupKeyUpdate(payload.data, from: convKey)
                }
            case .verifyChallenge, .verifyResponse, .vouch, .voiceFrame, .privateFile, .authenticatedPeerState, .nostrRouteExchange, .uwbHandshake, .wifiBulkOffer, .wifiBulkAccept:
                break
            }
        }
    }

    /// Resolves the Noise static key behind a Nostr pubkey via the favorites
    /// store. Lives here because the inbound DM path needs it per message.
    @MainActor
    func findNoiseKey(for nostrPubkey: String) -> Data? {
        guard let context else { return nil }
        if let noiseKey = context.favoriteNoiseKey(forNostrPubkey: nostrPubkey) {
            return noiseKey
        }
        SecureLogger.debug(
            "⚠️ No matching Noise key found for Nostr pubkey: \(nostrPubkey.prefix(16))...",
            category: .nostr
        )
        return nil
    }
}

extension NostrInboundPipeline {
    /// Client-side mirror of the relay-side `since` filter on DM
    /// subscriptions: a relay that ignores `since` — or replays archived
    /// events — must not inject stale or future-dated DMs. The inner rumor
    /// timestamp is the sender's true send time (only the outer gift wrap
    /// is randomized per NIP-17), so the plausible window is the
    /// subscription lookback plus tolerated clock skew on both ends.
    /// Internal (not private) so tests can pin the window directly.
    static func isPlausibleRumorTimestamp(_ ts: Int, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - TimeInterval(ts)
        return age >= -TransportConfig.nostrDMMaxClockSkewSeconds
            && age <= TransportConfig.nostrDMSubscribeLookbackSeconds
                + TransportConfig.nostrDMMaxClockSkewSeconds
    }
}

private extension NostrInboundPipeline {
    nonisolated static func decodeEmbeddedBitChatPacket(from content: String) -> BitchatPacket? {
        guard content.hasPrefix("bitchat1:") else { return nil }
        let encoded = String(content.dropFirst("bitchat1:".count))
        let maxBytes = FileTransferLimits.maxFramedFileBytes
        let maxEncoded = ((maxBytes + 2) / 3) * 4
        guard encoded.count <= maxEncoded else { return nil }
        guard let packetData = Base64URLCoding.decode(encoded),
              packetData.count <= maxBytes
        else {
            return nil
        }
        return BitchatPacket.from(packetData)
    }
}
