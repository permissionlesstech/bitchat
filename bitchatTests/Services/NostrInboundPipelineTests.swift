//
// NostrInboundPipelineTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Testing
@testable import bitchat

@Suite("NostrInboundPipeline Tests")
@MainActor
struct NostrInboundPipelineTests {

    @Test("NIP-25 updates a known geohash row without chat, presence or notification side effects")
    func geohashChatReaction() throws {
        let me = try NostrIdentity.generate()
        let author = try NostrIdentity.generate()
        let reactor = try NostrIdentity.generate()
        let gh = "u4pru"
        let ctx = MockInboundPipelineContext(accountIdentity: me)
        ctx.currentGeohash = gh
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))
        let chat = try NostrProtocol.createEphemeralGeohashEvent(content: "hello", geohash: gh, senderIdentity: author)
        pipeline.handleNostrEvent(chat)
        let target = try #require(ctx.publicMessages.first)
        #expect(target.geohashAuthorPubkey == author.publicKeyHex)
        ctx.store.setActiveChannel(.location(GeohashChannel(level: .city, geohash: gh)))
        ctx.store.append(target, to: .geohash(gh))
        let model = PublicChatModel(conversations: ctx.store)
        let cache = MessageReactionSummaryCache()
        func chips() -> [AggregatedReaction] {
            cache.summary(contextKey: gh, messages: model.messages, isCurrentUser: { _ in false }).reactions(for: target)
        }
        #expect(chips().isEmpty)
        let revision = model.timelineRevision
        let tags = [["g", gh], ["e", chat.id], ["p", author.publicKeyHex], ["k", "20000"]]
        func react(_ signer: NostrIdentity, _ tags: [[String]], _ content: String) throws -> NostrEvent {
            try NostrEvent(pubkey: signer.publicKeyHex, createdAt: Date(), kind: .reaction,
                           tags: tags, content: content).sign(with: signer.schnorrSigningKey())
        }
        let event = try react(reactor, tags, "🔥")
        pipeline.handleNostrEvent(event, isHistoryReplay: true)
        #expect(model.timelineRevision > revision)
        #expect(chips() == [AggregatedReaction(emoji: "🔥", count: 1, includesCurrentUser: false)])
        let afterReaction = model.timelineRevision
        pipeline.handleNostrEvent(event)
        // Same actor, different signed event, still one vote (not a toggle).
        pipeline.handleNostrEvent(try react(reactor, [["g", gh], ["e", chat.id]], "🔥"))
        #expect(model.timelineRevision == afterReaction)
        pipeline.handleNostrEvent(try react(me, tags, "🔥"))
        #expect(chips() == [AggregatedReaction(emoji: "🔥", count: 2, includesCurrentUser: true)])
        #expect(model.messages.map(\.id) == [chat.id])
        #expect(ctx.publicMessages.count == 1)
        #expect(ctx.recordedGeoParticipants.count == 1)
        #expect(ctx.checkedMentions.count == 1)
        #expect(ctx.hapticsSent.count == 1)
        #expect(ctx.keyMappings[PeerID(nostr: reactor.publicKeyHex)] == nil)

        let beforeInvalid = model.timelineRevision
        let checks = ctx.reactionRateChecks
        let wrongAuthor = String(author.publicKeyHex.prefix(8)) + String(repeating: "0", count: 56)
        for invalid in [
            [["g", gh], ["e", chat.id], ["p", wrongAuthor]],
            [["g", gh], ["e", chat.id], ["k", "1"]],
            [["g", gh], ["e", chat.id], ["e", String(repeating: "a", count: 64)]],
            [["g", gh], ["e", String(chat.id.prefix(8))]],
            [["g", "dr5ru"], ["e", chat.id]],
            [["e", chat.id]], [["g", gh]]
        ] {
            pipeline.handleNostrEvent(try react(reactor, invalid, "👍"))
        }
        pipeline.handleNostrEvent(try react(reactor, tags, "not an emoji"))
        ctx.blockedPubkeys.insert(reactor.publicKeyHex)
        pipeline.handleNostrEvent(try react(reactor, tags, "👍"))
        #expect(model.timelineRevision == beforeInvalid)
        #expect(ctx.reactionRateChecks == checks)
        #expect(chips().count == 1)
        let restored = try JSONDecoder().decode(BitchatMessage.self, from: JSONEncoder().encode(target))
        #expect(restored.geohashAuthorPubkey == nil)
        #expect(restored.geohashReactionActors.isEmpty)
    }

    @Test("Full IDs, channel scope, pending targets and mixed legacy/NIP-25 reactions")
    func geohashReactionResolution() throws {
        let store = ConversationStore()
        let pending = PublicMessagePipeline()
        defer { pending.reset() }
        let author = String(repeating: "b", count: 64)
        let reactor = String(repeating: "a", count: 64)
        let gh = "u4pru"
        func row(_ id: String, _ text: String, by pubkey: String) -> BitchatMessage {
            BitchatMessage(id: id, sender: "user", content: text, timestamp: Date(), isRelay: false,
                           senderPeerID: PeerID(nostr: pubkey), geohashAuthorPubkey: pubkey)
        }
        let first = row("deadbeef" + String(repeating: "1", count: 56), "first", by: author)
        let second = row("deadbeef" + String(repeating: "2", count: 56), "second", by: author)
        store.append(first, to: .geohash(gh))
        pending.enqueue(second, to: .geohash(gh))
        for (content, emoji) in [("+", "❤️"), ("", "❤️"), ("-", "👎")] {
            let event = NostrEvent(pubkey: reactor, createdAt: Date(), kind: .reaction, tags: [
                ["g", gh], ["e", first.id], ["e", second.id], ["p", reactor], ["p", author]
            ], content: content)
            let reaction = try #require(NostrProtocol.parseGeohashChatReaction(event, geohash: gh))
            #expect(reaction.emoji == emoji)
            store.applyGeohashReaction(reaction, isSelf: false, pending: pending) { true }
        }
        #expect(first.geohashReactionActors.isEmpty)
        #expect(second.geohashReactionActors == ["❤️": [reactor], "👎": [reactor]])
        #expect(store.conversation(for: .geohash(gh)).messages.count == 1)
        let legacy = row("control", "[react:deadbeef:❤️]", by: reactor)
        let summary = MessageReactionSummaryCache().summary(contextKey: gh, messages: [second, legacy]) { _ in false }
        #expect(summary.reactions(for: second).first == AggregatedReaction(emoji: "❤️", count: 1, includesCurrentUser: false))
        #expect(summary.consumedControlMessageIDs == [legacy.id])
        let elsewhere = NostrProtocol.GeohashChatReaction(geohash: "dr5ru", targetID: second.id,
                                                        targetAuthor: author, emoji: "🔥", reactor: reactor)
        store.applyGeohashReaction(elsewhere, isSelf: false, pending: pending) { true }
        let limited = NostrProtocol.GeohashChatReaction(geohash: gh, targetID: second.id,
                                                      targetAuthor: author, emoji: "🔥", reactor: reactor)
        store.applyGeohashReaction(limited, isSelf: false, pending: pending) { false }
        #expect(second.geohashReactionActors["🔥"] == nil)
        #expect(store.conversationsByID[.geohash("dr5ru")] == nil)
    }

    @Test("A block removes only that signer's NIP-25 votes, only in that geohash")
    func removeGeohashReactionsByActor() {
        let store = ConversationStore()
        let blocked = String(repeating: "a", count: 64)
        let kept = String(repeating: "c", count: 64)
        let author = String(repeating: "b", count: 64)
        func row(_ id: String, in gh: String) -> BitchatMessage {
            let message = BitchatMessage(id: id, sender: "user", content: id, timestamp: Date(), isRelay: false,
                                         senderPeerID: PeerID(nostr: author), geohashAuthorPubkey: author)
            store.append(message, to: .geohash(gh))
            return message
        }
        let both = row("both", in: "u4pru")
        let onlyKept = row("kept", in: "u4pru")
        let elsewhere = row("elsewhere", in: "dr5ru")
        for (message, actor, emoji) in [(both, blocked, "🔥"), (both, blocked, "👍"), (both, kept, "🔥"),
                                        (onlyKept, kept, "👍"), (elsewhere, blocked, "🔥")] {
            #expect(message.addGeohashReaction(emoji: emoji, actor: actor))
        }
        store.setActiveChannel(.location(GeohashChannel(level: .city, geohash: "u4pru")))
        let model = PublicChatModel(conversations: store)
        let revision = model.timelineRevision

        store.removeGeohashReactions(byActor: blocked, inGeohash: "U4PRU")

        #expect(both.geohashReactionActors == ["🔥": [kept]])
        #expect(onlyKept.geohashReactionActors == ["👍": [kept]])
        #expect(elsewhere.geohashReactionActors == ["🔥": [blocked]])
        // The row is published again, so the chips redraw.
        #expect(model.timelineRevision > revision)
        #expect(!onlyKept.removeGeohashReactions(byActor: blocked))
    }

    @Test("Standard NIP-17 plaintext DM resolves favorite/hybrid/fallback convKey and records interop mode")
    func standardNIP17PlaintextDMDelivery() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let hybridNoiseKey = Data((1...32).map(UInt8.init))
        let hybridPeerID = PeerID(hexData: hybridNoiseKey)

        let ctx = MockInboundPipelineContext(accountIdentity: recipient)
        ctx.hybridRoutes[sender.publicKeyHex] = hybridPeerID
        let interopStore = NostrPeerInteropStore()
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx), peerInteropStore: interopStore)

        let giftWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "hello from damus",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        await pipeline.processNostrMessage(giftWrap)

        #expect(ctx.processedEventIDs.contains(giftWrap.id))
        #expect(ctx.standardNIP17Messages.count == 1)
        let delivered = try #require(ctx.standardNIP17Messages.first)
        #expect(delivered.content == "hello from damus")
        #expect(delivered.convKey == hybridPeerID)
        #expect(!delivered.isSelfCopy)
        #expect(delivered.giftWrapID == giftWrap.id)
        #expect(delivered.messageID.count == 64)
        #expect(ctx.keyMappings[hybridPeerID] == sender.publicKeyHex)
        #expect(interopStore.mode(forPubkeyHex: sender.publicKeyHex) == .standardNIP17Plaintext)

        // Duplicate delivery of the same gift-wrap ID is ignored.
        await pipeline.processNostrMessage(giftWrap)
        #expect(ctx.standardNIP17Messages.count == 1)
    }

    @Test("Standard NIP-17 self-copy restores peer route, originalMessageID, and wire mode hint")
    func standardNIP17SelfCopyRestoresTargetPeerAndOriginalID() async throws {
        let me = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let favNoiseKey = Data((40..<72).map(UInt8.init))

        let ctx = MockInboundPipelineContext(accountIdentity: me)
        ctx.favoriteNoiseKeys[peer.publicKeyHex] = favNoiseKey
        let interopStore = NostrPeerInteropStore()
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx), peerInteropStore: interopStore)

        let selfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "sent from my ipad",
            peerRecipientPubkey: peer.publicKeyHex,
            senderIdentity: me,
            originalMessageID: "orig-msg-42",
            peerWireMode: .bitchatNIP44v2
        )

        await pipeline.processNostrMessage(selfCopy)

        #expect(ctx.standardNIP17Messages.count == 1)
        let delivered = try #require(ctx.standardNIP17Messages.first)
        #expect(delivered.isSelfCopy)
        #expect(delivered.messageID == "orig-msg-42")
        #expect(delivered.convKey == PeerID(hexData: favNoiseKey))
        #expect(interopStore.mode(forPubkeyHex: peer.publicKeyHex) == .bitchatNIP44v2)
    }

    @Test("Default NostrInboundPipeline and NostrTransport.Dependencies initializers isolate peerInteropStore from .shared")
    func defaultInitializersIsolatePeerInteropStoreFromSharedSingleton() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: recipient)
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))

        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "isolated mode check",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        await pipeline.processNostrMessage(wrap)
        #expect(ctx.standardNIP17Messages.count == 1)
        #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: sender.publicKeyHex) == nil)

        let deps = NostrTransport.Dependencies(
            notificationCenter: NotificationCenter(),
            loadFavorites: { [:] },
            favoriteStatusForNoiseKey: { _ in nil },
            favoriteStatusForPeerID: { _ in nil },
            currentIdentity: { nil },
            registerPendingGiftWrap: { _ in },
            sendEvent: { _ in },
            scheduleAfter: { _, _ in },
            relayConnectivity: { Empty().eraseToAnyPublisher() }
        )
        #expect(deps.peerInteropStore !== NostrPeerInteropStore.shared)
        deps.peerInteropStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: sender.publicKeyHex)
        #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: sender.publicKeyHex) == nil)
    }

    @Test("Account DM drops blank, oversized, verify-prefix, undecryptable, and stale rumor gift wraps")
    func dropsInvalidAccountGiftWrapsAndMarksProcessed() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let wrongRecipient = try NostrIdentity.generate()

        let ctx = MockInboundPipelineContext(accountIdentity: recipient)
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))

        let blankWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "   \n\t  ",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let oversizedWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: String(repeating: "x", count: 16_385),
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let verifyWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "verify:abc123",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let staleWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "ancient rumor",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: Date(timeIntervalSince1970: 1_000_000_000)
        )
        let wrongKeyWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "not for me",
            recipientPubkey: wrongRecipient.publicKeyHex,
            senderIdentity: sender
        )
        // Self-copy with no peer p-tag (only our own pubkey) must be dropped.
        let orphanSelfWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "orphan self",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: recipient
        )

        for wrap in [blankWrap, oversizedWrap, verifyWrap, staleWrap, orphanSelfWrap] {
            await pipeline.processNostrMessage(wrap)
            #expect(ctx.processedEventIDs.contains(wrap.id))
        }
        // A wrap addressed to another key is dropped before it is recorded,
        // so it never uses up the event for the identity it does address.
        await pipeline.processNostrMessage(wrongKeyWrap)
        #expect(!ctx.processedEventIDs.contains(wrongKeyWrap.id))
        #expect(ctx.standardNIP17Messages.isEmpty)
        #expect(ctx.privateMessages.isEmpty)
    }

    /// A relay can send a wrap on a subscription it does not match. An
    /// account wrap that reaches the location subscription first must still
    /// reach the account (and get its ack). A wrap that names two of our
    /// identities is dropped by both, so neither handles it before the other.
    @Test("A gift wrap is only handled, and recorded, by the identity its p tag names")
    func giftWrapForAnotherIdentityDoesNotUseUpTheEvent() async throws {
        let sender = try NostrIdentity.generate()
        let account = try NostrIdentity.generate()
        let location = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: account)
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))
        let encoded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: "hi", messageID: "m-1"))
        let accountWrap = try NostrProtocol.createPrivateMessage(
            content: encoded, recipientPubkey: account.publicKeyHex, senderIdentity: sender
        )

        pipeline.handleGiftWrap(accountWrap, id: location, geohash: "u4pruy")
        #expect(!ctx.processedEventIDs.contains(accountWrap.id))

        await pipeline.processNostrMessage(accountWrap)
        #expect(await TestHelpers.waitUntil({ ctx.privateMessages.count == 1 }, timeout: TestConstants.longTimeout))
        #expect(ctx.privateMessages.first?.isGeohashDM == false)
        #expect(ctx.processedEventIDs.contains(accountWrap.id))

        let twoTagWrap = try NostrEvent(from: [
            "id": String(repeating: "9", count: 64),
            "pubkey": accountWrap.pubkey,
            "created_at": accountWrap.created_at,
            "kind": accountWrap.kind,
            "tags": [["p", location.publicKeyHex], ["p", account.publicKeyHex]],
            "content": accountWrap.content,
            "sig": accountWrap.sig ?? ""
        ])
        pipeline.handleGiftWrap(twoTagWrap, id: location, geohash: "u4pruy")
        await pipeline.processNostrMessage(twoTagWrap)
        #expect(!ctx.processedEventIDs.contains(twoTagWrap.id))
        #expect(ctx.privateMessages.count == 1)
    }

    @Test("Hybrid group message, invite, and key update route on account DM and stay blocked on GeoDM")
    func hybridGroupRoutingAndGeoDMIsolation() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let senderPeerID = PeerID(str: "0123456789abcdef")
        let recipientPeerID = PeerID(nostr_: recipient.publicKeyHex)

        let ctx = MockInboundPipelineContext(accountIdentity: recipient)
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))

        let groupMsgBytes = Data("sealed-group-msg".utf8)
        let groupInviteBytes = Data("sealed-group-invite".utf8)
        let groupKeyUpdateBytes = Data("sealed-group-key-update".utf8)

        let embeddedMsg = try #require(NostrEmbeddedBitChat.encodeGroupMessageForNostr(
            payload: groupMsgBytes,
            recipientPeerID: recipientPeerID,
            senderPeerID: senderPeerID
        ))
        let embeddedInvite = try #require(NostrEmbeddedBitChat.encodeGroupStateForNostr(
            type: .groupInvite,
            payload: groupInviteBytes,
            recipientPeerID: recipientPeerID,
            senderPeerID: senderPeerID
        ))
        let embeddedKeyUpdate = try #require(NostrEmbeddedBitChat.encodeGroupStateForNostr(
            type: .groupKeyUpdate,
            payload: groupKeyUpdateBytes,
            recipientPeerID: recipientPeerID,
            senderPeerID: senderPeerID
        ))

        let msgWrap = try NostrProtocol.createPrivateMessage(content: embeddedMsg, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let inviteWrap = try NostrProtocol.createPrivateMessage(content: embeddedInvite, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let keyUpdateWrap = try NostrProtocol.createPrivateMessage(content: embeddedKeyUpdate, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)

        ctx.groupRosterReady = false
        for event in [msgWrap, inviteWrap, keyUpdateWrap] {
            await pipeline.processNostrMessage(event)
            #expect(!ctx.processedEventIDs.contains(event.id))
        }
        #expect(ctx.groupMessages.isEmpty && ctx.groupInvites.isEmpty && ctx.groupKeyUpdates.isEmpty)
        ctx.groupRosterReady = true
        ctx.hasGroupMessageKey = false
        await pipeline.processNostrMessage(msgWrap)
        #expect(!ctx.processedEventIDs.contains(msgWrap.id))
        ctx.hasGroupMessageKey = true
        await pipeline.processNostrMessage(msgWrap)
        await pipeline.processNostrMessage(inviteWrap)
        await pipeline.processNostrMessage(keyUpdateWrap)

        #expect(ctx.groupMessages.map(\.0) == [groupMsgBytes])
        #expect(ctx.groupInvites.map(\.0) == [groupInviteBytes])
        #expect(ctx.groupKeyUpdates.map(\.0) == [groupKeyUpdateBytes])

        // Re-sending group invites/keyUpdates via GeoDM (handleGiftWrap) must NOT invoke group handlers.
        let geoInviteWrap = try NostrProtocol.createPrivateMessage(content: embeddedInvite, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let geoKeyUpdateWrap = try NostrProtocol.createPrivateMessage(content: embeddedKeyUpdate, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        pipeline.handleGiftWrap(geoInviteWrap, id: recipient, geohash: "u4pru")
        pipeline.handleGiftWrap(geoKeyUpdateWrap, id: recipient, geohash: "u4pru")
        let geoSettled = await TestHelpers.waitUntil(
            { ctx.processedEventIDs.contains(geoInviteWrap.id) && ctx.processedEventIDs.contains(geoKeyUpdateWrap.id) },
            timeout: TestConstants.longTimeout
        )
        #expect(geoSettled)
        #expect(ctx.groupInvites.count == 1)
        #expect(ctx.groupKeyUpdates.count == 1)
    }

    @Test("Blocked Nostr sender's group message is marked processed without recording wire mode or buffering")
    func blockedSenderGroupMessageIsDroppedAndMarkedProcessed() async throws {
        let blocked = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: recipient)
        ctx.blockedPubkeys.insert(blocked.publicKeyHex.lowercased())
        ctx.hasGroupMessageKey = false
        let interop = NostrPeerInteropStore()
        let pipeline = NostrInboundPipeline(
            context: ctx,
            presence: GeoPresenceTracker(context: ctx),
            peerInteropStore: interop
        )

        let embedded = try #require(NostrEmbeddedBitChat.encodeGroupMessageForNostr(
            payload: Data("blocked-group-msg".utf8),
            recipientPeerID: PeerID(nostr_: recipient.publicKeyHex),
            senderPeerID: PeerID(str: "0123456789abcdef")
        ))
        let wrap = try NostrProtocol.createPrivateMessage(
            content: embedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: blocked
        )

        await pipeline.processNostrMessage(wrap)
        #expect(ctx.processedEventIDs.contains(wrap.id))
        #expect(ctx.groupMessages.isEmpty)
        #expect(interop.mode(forPubkeyHex: blocked.publicKeyHex) == nil)
    }

    @Test("handleNostrMessage handles missing identity and panic-wipe generation fence")
    func handleNostrMessageMissingIdentityAndWipeFence() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "before wipe",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        // When no account identity is available, event is not marked processed.
        let noIDCtx = MockInboundPipelineContext(accountIdentity: nil)
        let noIDPipeline = NostrInboundPipeline(context: noIDCtx, presence: GeoPresenceTracker(context: noIDCtx))
        noIDPipeline.handleNostrMessage(wrap)
        #expect(!noIDCtx.processedEventIDs.contains(wrap.id))

        // Invalidating in-flight decrypts immediately after scheduling drops delivery.
        let wipeCtx = MockInboundPipelineContext(accountIdentity: recipient)
        let wipePipeline = NostrInboundPipeline(context: wipeCtx, presence: GeoPresenceTracker(context: wipeCtx))
        wipePipeline.handleNostrMessage(wrap)
        wipePipeline.invalidateInFlightDecrypts()

        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(wipeCtx.standardNIP17Messages.isEmpty)
        #expect(!wipeCtx.processedEventIDs.contains(wrap.id))
    }

    @Test("GeoDM handleGiftWrap binds geohash and routes private messages, delivered acks, and read receipts")
    func geoDMGiftWrapRoutesPayloadsAndRegistersGeohash() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: recipient)
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))

        let pmEncoded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: "geo hello", messageID: "geo-1"))
        let deliveredEncoded = try #require(NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .delivered, messageID: "geo-1"))
        let readEncoded = try #require(NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .readReceipt, messageID: "geo-1"))

        let pmWrap = try NostrProtocol.createPrivateMessage(content: pmEncoded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let delWrap = try NostrProtocol.createPrivateMessage(content: deliveredEncoded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let readWrap = try NostrProtocol.createPrivateMessage(content: readEncoded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)

        pipeline.handleGiftWrap(pmWrap, id: recipient, geohash: "9q8yy")
        pipeline.handleGiftWrap(delWrap, id: recipient, geohash: "9q8yy")
        pipeline.handleGiftWrap(readWrap, id: recipient, geohash: "9q8yy")

        let done = await TestHelpers.waitUntil(
            { ctx.privateMessages.count == 1 && ctx.deliveredAcks.count == 1 && ctx.readReceipts.count == 1 },
            timeout: TestConstants.longTimeout
        )
        #expect(done)
        let expectedConvKey = PeerID(nostr_: sender.publicKeyHex, geohash: "9q8yy")
        #expect(ctx.geoDMGeohashes == [expectedConvKey: "9q8yy"])
        #expect(ctx.keyMappings[expectedConvKey] == sender.publicKeyHex)
        #expect(ctx.privateMessages.first?.isGeohashDM == true)
        #expect(ctx.privateMessages.allSatisfy { $0.convKey == expectedConvKey })
        #expect(ctx.deliveredAcks.first?.2 == expectedConvKey)
        #expect(ctx.readReceipts.first?.2 == expectedConvKey)
    }

    @Test("Account DM and location DMs from one key land in three threads")
    func accountAndLocationDMsFromOneKeyUseSeparateThreads() async throws {
        let sender = try NostrIdentity.generate()
        let account = try NostrIdentity.generate()
        let location = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: account)
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))

        func pmWrap(_ messageID: String, to recipient: NostrIdentity) throws -> NostrEvent {
            let encoded = try #require(
                NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: messageID, messageID: messageID)
            )
            return try NostrProtocol.createPrivateMessage(
                content: encoded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender
            )
        }

        await pipeline.processNostrMessage(try pmWrap("account-1", to: account))
        pipeline.handleGiftWrap(try pmWrap("geo-1", to: location), id: location, geohash: "u4pruy")
        pipeline.handleGiftWrap(try pmWrap("geo-2", to: location), id: location, geohash: "9q8yy")
        #expect(await TestHelpers.waitUntil({ ctx.privateMessages.count == 3 }, timeout: TestConstants.longTimeout))

        let threadByMessageID = Dictionary(uniqueKeysWithValues: ctx.privateMessages.map {
            (PrivateMessagePacket.decode(from: $0.payload.data)?.messageID ?? "", $0.convKey)
        })
        let accountThread = PeerID(nostr_: sender.publicKeyHex)
        let firstLocation = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let secondLocation = PeerID(nostr_: sender.publicKeyHex, geohash: "9q8yy")
        #expect(threadByMessageID == ["account-1": accountThread, "geo-1": firstLocation, "geo-2": secondLocation])
        #expect(ctx.geoDMGeohashes == [firstLocation: "u4pruy", secondLocation: "9q8yy"])
        #expect(ctx.geoDMGeohashes[accountThread] == nil)
    }

    @Test("A location DM without a known geohash is dropped, not put on the account thread")
    func locationDMWithoutGeohashIsDropped() async throws {
        let sender = try NostrIdentity.generate()
        let location = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: try NostrIdentity.generate())
        ctx.currentGeohash = nil
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))
        let encoded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: "hi", messageID: "geo-1"))
        let wrap = try NostrProtocol.createPrivateMessage(
            content: encoded, recipientPubkey: location.publicKeyHex, senderIdentity: sender
        )

        pipeline.handleGiftWrap(wrap, id: location)
        #expect(await TestHelpers.waitUntil({ ctx.processedEventIDs.contains(wrap.id) }, timeout: TestConstants.longTimeout))
        #expect(ctx.privateMessages.isEmpty)
        #expect(ctx.geoDMGeohashes.isEmpty)
        #expect(ctx.keyMappings.isEmpty)
    }

    @Test("Geo public event pipeline handles blocking, self-echo, nicknames, teleport history, and mentions")
    func geoPublicEventPipelineBranches() throws {
        let me = try NostrIdentity.generate()
        let alice = try NostrIdentity.generate()
        let blocked = try NostrIdentity.generate()
        let ctx = MockInboundPipelineContext(accountIdentity: me)
        ctx.currentGeohash = "u4pru"
        ctx.derivedGeoIdentity = me
        ctx.blockedPubkeys.insert(blocked.publicKeyHex.lowercased())
        let pipeline = NostrInboundPipeline(context: ctx, presence: GeoPresenceTracker(context: ctx))
        let now = Date()

        func makeSignedGeoEvent(
            identity: NostrIdentity,
            createdAt: Date = now,
            kind: NostrProtocol.EventKind = .ephemeralEvent,
            tags: [[String]] = [],
            content: String
        ) throws -> NostrEvent {
            try NostrEvent(
                pubkey: identity.publicKeyHex,
                createdAt: createdAt,
                kind: kind,
                tags: tags,
                content: content
            ).sign(with: identity.schnorrSigningKey())
        }

        // 1. Blocked sender is dropped.
        let blockedEvent = try makeSignedGeoEvent(identity: blocked, content: "spam")
        pipeline.handleNostrEvent(blockedEvent)
        #expect(ctx.publicMessages.isEmpty)

        // 2. Recent self-echo records presence without duplicating message.
        let selfEcho = try makeSignedGeoEvent(identity: me, content: "my own msg")
        pipeline.handleNostrEvent(selfEcho)
        #expect(ctx.publicMessages.isEmpty)
        #expect(ctx.recordedGeoParticipants.contains { $0.0 == me.publicKeyHex })

        // 3. Empty-content teleport presence event marks teleported without emitting a chat message.
        let emptyTeleport = try makeSignedGeoEvent(
            identity: alice,
            tags: [["n", "Alice"], ["t", "teleport"]],
            content: "   "
        )
        pipeline.handleNostrEvent(emptyTeleport)
        #expect(ctx.geoNicknames[alice.publicKeyHex] == "Alice")
        #expect(ctx.publicMessages.isEmpty)

        // 4. Live message with @mention triggers mention check + haptic; history replay suppresses both.
        let liveMsg = try makeSignedGeoEvent(
            identity: alice,
            tags: [["n", "Alice"]],
            content: "hi @jack"
        )
        pipeline.handleNostrEvent(liveMsg, isHistoryReplay: false)
        #expect(ctx.publicMessages.count == 1)
        #expect(ctx.publicMessages[0].mentions == ["jack"])
        #expect(ctx.checkedMentions.count == 1)
        #expect(ctx.hapticsSent.count == 1)

        let replayMsg = try makeSignedGeoEvent(
            identity: alice,
            createdAt: now.addingTimeInterval(-120),
            content: "earlier @jack"
        )
        pipeline.handleNostrEvent(replayMsg, isHistoryReplay: true)
        #expect(ctx.publicMessages.count == 2)
        #expect(ctx.checkedMentions.count == 1)
        #expect(ctx.hapticsSent.count == 1)

        // 5. Dedicated presence kind never emits a chat message.
        let presenceEvt = try makeSignedGeoEvent(
            identity: alice,
            kind: .geohashPresence,
            content: ""
        )
        pipeline.handleNostrEvent(presenceEvt)
        #expect(ctx.publicMessages.count == 2)
    }
}

@MainActor
private final class MockInboundPipelineContext: NostrInboundPipelineContext, GeoPresenceContext {
    let store = ConversationStore()
    var reactionRateChecks = 0
    func applyGeohashReaction(_ reaction: NostrProtocol.GeohashChatReaction, isSelf: Bool) {
        store.applyGeohashReaction(reaction, isSelf: isSelf) {
            reactionRateChecks += 1
            return true
        }
    }

    var currentGeohash: String?
    var activeChannel: ChannelID = .mesh
    var lastGeoNotificationAt: [String: Date] = [:]
    var geoNicknames: [String: String] = [:]
    var teleportedGeoCount: Int { teleportedPubkeys.count }
    var spamFilter = SpamFilter()

    var accountIdentity: NostrIdentity?
    var derivedGeoIdentity: NostrIdentity?
    var processedEventIDs: Set<String> = []
    var blockedPubkeys: Set<String> = []
    var favoriteNoiseKeys: [String: Data] = [:]
    var hybridRoutes: [String: PeerID] = [:]
    var keyMappings: [PeerID: String] = [:]
    var geoDMGeohashes: [PeerID: String] = [:]
    var recordedGeoParticipants: [(String, Date)] = []
    var teleportedPubkeys: Set<String> = []
    var publicMessages: [BitchatMessage] = []
    var checkedMentions: [BitchatMessage] = []
    var hapticsSent: [BitchatMessage] = []
    var privateMessages: [(payload: NoisePayload, senderPubkey: String, convKey: PeerID, isGeohashDM: Bool, giftWrapID: String?)] = []
    var deliveredAcks: [(NoisePayload, String, PeerID)] = []
    var readReceipts: [(NoisePayload, String, PeerID)] = []
    var groupRosterReady = true
    func waitForGroupRoster() async -> Bool { groupRosterReady }
    var groupInvites: [(Data, PeerID)] = []
    var groupKeyUpdates: [(Data, PeerID)] = []
    var groupMessages: [(Data, Date)] = []
    var standardNIP17Messages: [(messageID: String, content: String, senderPubkey: String, convKey: PeerID, isSelfCopy: Bool, giftWrapID: String?)] = []

    init(accountIdentity: NostrIdentity?) {
        self.accountIdentity = accountIdentity
    }

    func hasProcessedNostrEvent(_ eventID: String) -> Bool { processedEventIDs.contains(eventID) }
    func recordProcessedNostrEvent(_ eventID: String) { processedEventIDs.insert(eventID) }
    func recordProcessedEphemeralNostrEvent(_ eventID: String) { processedEventIDs.insert(eventID) }

    func deriveNostrIdentity(forGeohash _: String) throws -> NostrIdentity {
        guard let id = derivedGeoIdentity ?? accountIdentity else {
            throw NSError(domain: "MockInboundPipelineContext", code: 1)
        }
        return id
    }

    func currentNostrIdentity() -> NostrIdentity? { accountIdentity }
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool { blockedPubkeys.contains(pubkeyHexLowercased) }
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String { geoNicknames[pubkeyHex] ?? "anon#\(pubkeyHex.prefix(4))" }

    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? { favoriteNoiseKeys[nostrPubkey.lowercased()] }
    func hybridAccountDMConversationKey(forNostrPubkey nostrPubkey: String) -> PeerID? { hybridRoutes[nostrPubkey.lowercased()] }

    func setGeoNickname(_ nickname: String, forPubkey pubkeyHex: String) { geoNicknames[pubkeyHex] = nickname }
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) { keyMappings[peerID] = pubkey }
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) { geoDMGeohashes[peerID] = geohash }
    @discardableResult
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool {
        recordedGeoParticipants.append((pubkeyHex, seenAt))
        return true
    }

    func recordGeoParticipant(pubkeyHex: String, geohash _: String, seenAt: Date) {
        recordedGeoParticipants.append((pubkeyHex, seenAt))
    }

    func geoParticipantCount(for _: String) -> Int { recordedGeoParticipants.count }
    func markGeoTeleported(_ pubkeyHexLowercased: String) { teleportedPubkeys.insert(pubkeyHexLowercased) }
    @discardableResult
    func appendGeohashMessageIfAbsent(_ message: BitchatMessage, toGeohash _: String) -> Bool {
        publicMessages.append(message)
        return true
    }
    func notifyGeohashActivity(geohash _: String, bodyPreview _: String) {}

    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool {
        publicMessages.append(message)
        return true
    }

    func checkForMentions(_ message: BitchatMessage) { checkedMentions.append(message) }
    func sendHapticFeedback(for message: BitchatMessage) { hapticsSent.append(message) }
    func parseMentions(from content: String) -> [String] {
        content.split(separator: " ")
            .filter { $0.hasPrefix("@") }
            .map { String($0.dropFirst()) }
    }

    func handlePrivateMessage(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID, id _: NostrIdentity, messageTimestamp _: Date) {
        privateMessages.append((payload, senderPubkey, convKey, false, nil))
    }

    func handlePrivateMessage(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID, id _: NostrIdentity, messageTimestamp _: Date, isGeohashDM: Bool, giftWrapID: String?) {
        privateMessages.append((payload, senderPubkey, convKey, isGeohashDM, giftWrapID))
    }

    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        deliveredAcks.append((payload, senderPubkey, convKey))
    }

    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        readReceipts.append((payload, senderPubkey, convKey))
    }

    func handleNostrGroupInvite(_ payload: Data, from senderPeerID: PeerID) {
        groupInvites.append((payload, senderPeerID))
    }

    func handleNostrGroupKeyUpdate(_ payload: Data, from senderPeerID: PeerID) {
        groupKeyUpdates.append((payload, senderPeerID))
    }

    var hasGroupMessageKey = true
    func handleNostrGroupMessage(_ payload: Data, timestamp: Date) -> Bool {
        guard hasGroupMessageKey else { return false }
        groupMessages.append((payload, timestamp))
        return true
    }

    func handleStandardNIP17Message(messageID: String, content: String, senderPubkey: String, convKey: PeerID, id _: NostrIdentity, messageTimestamp _: Date, isSelfCopy: Bool, giftWrapID: String?) {
        standardNIP17Messages.append((messageID, content, senderPubkey, convKey, isSelfCopy, giftWrapID))
    }
}
