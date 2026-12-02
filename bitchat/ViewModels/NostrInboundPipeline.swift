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
    func handleNostrGroupMessage(_ payload: Data, timestamp: Date)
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
}

extension NostrInboundPipelineContext {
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
    func handleNostrGroupMessage(_ payload: Data, timestamp: Date) {}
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
        guard !isSelfCopy,
              let packetData = PrivateMessagePacket(messageID: messageID, content: String(content.prefix(255))).encode() else {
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

extension ChatViewModel {
    // `currentGeohash`, the identity/blocking members, key mapping, and the
    // inbound message handlers already have witnesses on `ChatViewModel`.
    // The members below flatten nested service accesses into intent-named calls.

    func hasProcessedNostrEvent(_ eventID: String) -> Bool {
        deduplicationService.hasProcessedNostrEvent(eventID)
    }

    var isNostrEventPreloadSettled: Bool {
        deduplicationService.isNostrEventPreloadSettled
    }

    func waitForNostrEventPreload() async {
        await deduplicationService.waitForNostrEventPreload()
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
        let myFP = myNoiseFingerprint()
        for group in groupStore.groups {
            if let member = group.members.first(where: {
                $0.fingerprint != myFP
                    && FavoritesPersistenceService.nostrPubkeyHex(from: $0.nostrPubkeyHex) == normalized
            }) {
                let shortID = PeerID(str: String(member.fingerprint.prefix(16)))
                if let identity = identityManager.getCryptoIdentitiesByPeerIDPrefix(shortID)
                    .first(where: { $0.fingerprint == member.fingerprint }) {
                    return PeerID(hexData: identity.publicKey)
                }
                return shortID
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

    func handleNostrGroupMessage(_ payload: Data, timestamp: Date) {
        groupCoordinator.handleGroupMessagePayload(payload, timestamp: timestamp)
    }

    func handleStandardNIP17Message(
        messageID: String,
        content: String,
        senderPubkey: String,
        convKey: PeerID,
        id _: NostrIdentity,
        messageTimestamp: Date,
        isSelfCopy: Bool,
        giftWrapID: String? = nil
    ) {
        privateConversationCoordinator.handleStandardNIP17Message(
            messageID: messageID,
            content: content,
            senderPubkey: senderPubkey,
            convKey: convKey,
            messageTimestamp: messageTimestamp,
            isSelfCopy: isSelfCopy,
            giftWrapID: giftWrapID
        )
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
    }

    init(
        context: any NostrInboundPipelineContext,
        presence: GeoPresenceTracker,
        peerInteropStore: NostrPeerInteropStore = .shared
    ) {
        self.context = context
        self.presence = presence
        self.peerInteropStore = peerInteropStore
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
            || event.kind == NostrProtocol.EventKind.geohashPresence.rawValue),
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
            presence.scheduleMarkPeerTeleported(lowercasedPubkey, logged: true)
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
            mentions: mentions.isEmpty ? nil : mentions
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
        guard !context.hasProcessedNostrEvent(giftWrap.id),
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
        guard let recipientIdentity = context.currentNostrIdentity() else {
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
            guard let identity = context.currentNostrIdentity() else {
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

        // Cheap outer-wrap gate before the NIP-17 unwrap. Android may stamp
        // wraps up to 48h into the past; a wrap past the skew is never legitimate.
        guard Self.giftWrapTimestampVerdict(giftWrap.created_at) == .acceptable else {
            let label = isGeohashDM ? "GeoDM: dropping gift-wrap" : "Dropping Nostr DM"
            SecureLogger.warning("\(label) with implausible outer timestamp id=\(giftWrap.id.prefix(8))…", category: .session)
            return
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
            if !content.hasPrefix("bitchat1:") {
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
                    if let hintedMode = decrypted.selfCopyPeerWireMode,
                       peerInteropStore.mode(forPubkeyHex: peerPubkey) == nil {
                        peerInteropStore.recordMode(hintedMode, forPubkeyHex: peerPubkey)
                    }
                } else {
                    peerPubkey = senderPubkey.lowercased()
                    peerInteropStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerPubkey)
                }

                let messageID: String
                if isSelfCopy, let originalID = decrypted.originalMessageID {
                    messageID = originalID
                } else if decrypted.rumorID.count == 64 {
                    messageID = decrypted.rumorID
                } else {
                    let seed = "nip17:\(giftWrap.id):\(senderPubkey):\(rumorTimestamp)"
                    messageID = Data(seed.utf8).sha256Fingerprint()
                }

                await MainActor.run {
                    self.inFlightGiftWrapIDs.remove(giftWrap.id)
                    guard self.wipeGeneration == wipeGeneration,
                          !context.hasProcessedNostrEvent(giftWrap.id) else { return }
                    context.recordProcessedNostrEvent(giftWrap.id)
                    let convKey: PeerID
                    if let actualNoiseKey = self.findNoiseKey(for: peerPubkey) {
                        convKey = PeerID(hexData: actualNoiseKey)
                    } else if let hybridKey = context.hybridAccountDMConversationKey(forNostrPubkey: peerPubkey) {
                        convKey = hybridKey
                    } else {
                        convKey = PeerID(nostr_: peerPubkey)
                    }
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
            } else {
                let mode: NostrPeerWireMode = decrypted.format == .nip44v2 ? .bitchatNIP44v2 : .bitchatLegacyV2
                peerInteropStore.recordMode(mode, forPubkeyHex: senderPubkey)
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
            let groupPayload = packet.payload
            await MainActor.run {
                self.inFlightGiftWrapIDs.remove(giftWrap.id)
                guard self.wipeGeneration == wipeGeneration,
                      !context.hasProcessedNostrEvent(giftWrap.id) else { return }
                context.recordProcessedNostrEvent(giftWrap.id)
                context.handleNostrGroupMessage(groupPayload, timestamp: messageTimestamp)
            }
            return
        }

        guard packet.type == MessageType.noiseEncrypted.rawValue,
              let payload = NoisePayload.decode(packet.payload) else {
            _ = await finishRecordingIfValid()
            return
        }

        await MainActor.run {
            self.inFlightGiftWrapIDs.remove(giftWrap.id)
            // Drop pre-wipe plaintext if a panic wipe landed during the off-main decrypt.
            guard self.wipeGeneration == wipeGeneration,
                  !context.hasProcessedNostrEvent(giftWrap.id) else { return }
            context.recordProcessedNostrEvent(giftWrap.id)

            let convKey: PeerID
            if isGeohashDM {
                convKey = PeerID(nostr_: senderPubkey)
                if let geohash {
                    context.registerGeoDMGeohash(geohash, for: convKey)
                }
            } else {
                let actualSenderNoiseKey = self.findNoiseKey(for: senderPubkey)
                if let actualSenderNoiseKey {
                    convKey = PeerID(hexData: actualSenderNoiseKey)
                } else if let hybridKey = context.hybridAccountDMConversationKey(forNostrPubkey: senderPubkey) {
                    convKey = hybridKey
                } else {
                    convKey = PeerID(nostr_: senderPubkey)
                }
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
            case .verifyChallenge, .verifyResponse, .vouch, .voiceFrame, .privateFile, .authenticatedPeerState, .nostrRouteExchange:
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

    /// Accept an outer gift-wrap `created_at` that is not in the far future
    /// and not older than the randomization ceiling plus the inner delivery
    /// window and clock skew. Checked before decrypt so a hostile relay
    /// cannot force ECDH work with
    /// ancient or far-future wraps.
    enum GiftWrapTimestampVerdict: Equatable {
        case acceptable
        case tooOld
        case tooFarFuture
    }

    static func giftWrapTimestampVerdict(_ createdAt: Int, now: Date = Date()) -> GiftWrapTimestampVerdict {
        let age = now.timeIntervalSince1970 - TimeInterval(createdAt)
        let futureAllowance = TransportConfig.nostrDMMaxClockSkewSeconds
            + TransportConfig.nostrGiftWrapLegacyFutureJitterSeconds
        if age < -futureAllowance { return .tooFarFuture }
        if age > TransportConfig.nostrGiftWrapMaxAgeSeconds { return .tooOld }
        return .acceptable
    }

    static func isAcceptableGiftWrapTimestamp(_ createdAt: Int, now: Date = Date()) -> Bool {
        giftWrapTimestampVerdict(createdAt, now: now) == .acceptable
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
