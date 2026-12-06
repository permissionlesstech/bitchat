//
// NostrTransportTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Testing
import BitFoundation
@testable import bitchat

@Suite("NostrTransport Tests")
struct NostrTransportTests {
    typealias FavoriteRelationship = FavoritesPersistenceService.FavoriteRelationship

    @Test("Warm cache marks full and short IDs reachable")
    @MainActor
    func reachabilityCacheWarmsFromFavorites() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((0..<32).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let shortPeerID = fullPeerID.toShort()
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Alice"
        )
        let favorites = [noiseKey: relationship]

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { $0 == shortPeerID ? relationship : nil },
                currentIdentity: { nil }
            )
        )

        // Offline favorites are addressed by the full 64-hex noise key, so
        // both forms must resolve to the same reachability answer.
        #expect(transport.isPeerReachable(fullPeerID))
        #expect(transport.isPeerReachable(shortPeerID))
        #expect(!transport.isPeerReachable(PeerID(str: "feedfeedfeedfeed")))
    }

    @Test("Favorite status notification refreshes reachability cache")
    @MainActor
    func favoriteStatusNotificationRefreshesReachability() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((32..<64).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey).toShort()
        let notificationCenter = NotificationCenter()
        var favorites: [Data: FavoriteRelationship] = [:]

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in favorites.values.first },
                currentIdentity: { nil }
            )
        )

        #expect(!transport.isPeerReachable(peerID))

        favorites[noiseKey] = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Bob"
        )
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        let didRefresh = await TestHelpers.waitUntil({ transport.isPeerReachable(peerID) }, timeout: TestConstants.settleTimeout)
        #expect(didRefresh)
    }

    @Test("Prompt delivery requires both a known npub and a relay connection")
    @MainActor
    func canDeliverPromptlyTracksRelayConnectivity() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((0..<32).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Alice"
        )
        let connectivity = CurrentValueSubject<Bool, Never>(false)

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                loadFavorites: { [noiseKey: relationship] },
                relayConnectivity: { connectivity.eraseToAnyPublisher() }
            )
        )

        // Reachable (npub known) but relays down: the peer must not be
        // treated as promptly deliverable, or the router would skip the
        // courier and let the message rot in the Nostr send queue.
        #expect(transport.isPeerReachable(peerID))
        #expect(!transport.canDeliverPromptly(to: peerID))

        connectivity.send(true)
        let deliverable = await TestHelpers.waitUntil(
            { transport.canDeliverPromptly(to: peerID) },
            timeout: TestConstants.settleTimeout
        )
        #expect(deliverable)

        connectivity.send(false)
        let undeliverable = await TestHelpers.waitUntil(
            { !transport.canDeliverPromptly(to: peerID) },
            timeout: TestConstants.settleTimeout
        )
        #expect(undeliverable)
    }

    @Test("Relay connectivity transition updates prompt delivery synchronously before callback")
    @MainActor
    func relayConnectivityChangeUpdatesPromptDeliveryBeforeCallback() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((1..<33).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Alice"
        )
        let connectivity = CurrentValueSubject<Bool, Never>(false)

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                loadFavorites: { [noiseKey: relationship] },
                relayConnectivity: { connectivity.eraseToAnyPublisher() }
            )
        )

        var observedPromptStateInCallback: [Bool] = []
        transport.onRelayConnectivityChanged = { connected in
            // By the time the callback runs, canDeliverPromptly must already
            // match the new relay state (no async barrier race).
            observedPromptStateInCallback.append(transport.canDeliverPromptly(to: peerID) == connected)
        }

        connectivity.send(true)
        #expect(transport.canDeliverPromptly(to: peerID) == true)
        let callbackFired = await TestHelpers.waitUntil(
            { observedPromptStateInCallback.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(callbackFired)
        #expect(observedPromptStateInCallback == [true])
    }

    @Test("Private message resolves short peer ID and emits decryptable packet")
    @MainActor
    func sendPrivateMessageResolvesShortPeerID() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((64..<96).map(UInt8.init))
        let shortPeerID = PeerID(hexData: noiseKey).toShort()
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Carol"
        )
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { $0 == shortPeerID ? relationship : nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        transport.sendPrivateMessage("hello over nostr", to: shortPeerID, recipientNickname: "Carol", messageID: "pm-1")

        let didSend = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(didSend)
        let sentEvent = try #require(probe.sentEvents.first)
        let result = try decodeEmbeddedPayload(from: sentEvent, recipient: recipient)
        let privateMessage = try decodePrivateMessage(from: result.payload)

        #expect(result.senderPubkey == sender.publicKeyHex)
        #expect(privateMessage.messageID == "pm-1")
        #expect(privateMessage.content == "hello over nostr")
        #expect(result.packet.recipientID == shortPeerID.routingData)
        // Favorites DMs keep the mesh sender ID: the recipient already binds
        // this npub to our Noise key.
        #expect(result.packet.senderID == transport.senderPeerID.routingData)
        #expect(probe.pendingGiftWrapIDs.isEmpty)
    }

    @Test("Additional Nostr routes make non-favorite peers reachable and report relay OK")
    @MainActor
    func additionalNostrRoutesEnableNonFavoritePrivateMessagesAndReportRelayOK() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((128..<160).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let shortPeerID = fullPeerID.toShort()
        let probe = NostrTransportProbe()
        var relayShouldAccept = false
        var results: [(String, PeerID, Bool)] = []

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                sendEventImmediately: { event, completion in
                    probe.record(event: event)
                    completion(relayShouldAccept)
                },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")
        transport.onPrivateMessageSendResult = { messageID, peerID, accepted in
            results.append((messageID, peerID, accepted))
        }

        #expect(!transport.isPeerReachable(shortPeerID))
        #expect(!transport.isPeerReachable(fullPeerID))

        // Learn route via mutual DM / shared private group (no favorite entry).
        transport.updateAdditionalNostrRoutes([fullPeerID: recipient.publicKeyHex])
        #expect(transport.isPeerReachable(fullPeerID))
        #expect(transport.isPeerReachable(shortPeerID))

        // First attempt rejected by relays -> callback reports accepted == false.
        transport.sendPrivateMessage("retry me", to: shortPeerID, recipientNickname: "Eve", messageID: "pm-retry")
        let firstReported = await TestHelpers.waitUntil({ results.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(firstReported)
        let firstResult = try #require(results.first)
        #expect(firstResult.0 == "pm-retry")
        #expect(firstResult.1 == shortPeerID)
        #expect(firstResult.2 == false)

        // Second attempt accepted by relays -> callback reports accepted == true and decrypts cleanly.
        relayShouldAccept = true
        transport.sendPrivateMessage("retry me", to: shortPeerID, recipientNickname: "Eve", messageID: "pm-retry")
        let secondReported = await TestHelpers.waitUntil({ results.count == 2 }, timeout: TestConstants.settleTimeout)
        try #require(secondReported)
        try #require(results.count >= 2)
        try #require(probe.sentEvents.count >= 2)
        #expect(results[1].2 == true)

        let decoded = try decodeEmbeddedPayload(from: probe.sentEvents[1], recipient: recipient)
        let privateMessage = try decodePrivateMessage(from: decoded.payload)
        #expect(privateMessage.messageID == "pm-retry")
        #expect(privateMessage.content == "retry me")
        withExtendedLifetime(transport) {}
    }

    @Test("Favorite notification embeds current npub")
    @MainActor
    func sendFavoriteNotificationEmbedsCurrentIdentity() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((96..<128).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Dan"
        )
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        transport.sendFavoriteNotification(to: fullPeerID, isFavorite: true)

        let didSend = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(didSend)
        let sentEvent = try #require(probe.sentEvents.first)
        let result = try decodeEmbeddedPayload(from: sentEvent, recipient: recipient)
        let privateMessage = try decodePrivateMessage(from: result.payload)

        #expect(privateMessage.content == "[FAVORITED]:\(sender.npub)")
        withExtendedLifetime(transport) {}
    }

    @Test("Non-mutual favorite is not DM-reachable but can send favorite notifications")
    @MainActor
    func nonMutualFavoriteReachabilityAndUnfavoriteSnapshot() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((100..<132).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        var favorites: [Data: FavoriteRelationship] = [
            noiseKey: FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "OneSided",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                sendEvent: { probe.record(event: $0) }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        // One-sided favorite is NOT DM-reachable, but CAN receive [UNFAVORITED].
        #expect(!transport.isPeerReachable(fullPeerID))
        #expect(transport.canSendFavoriteNotification(to: fullPeerID))

        // Send [UNFAVORITED] and immediately delete the favorite entry on the
        // very next line: the captured npub snapshot must still deliver it.
        transport.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        // Reachability & notification cache updated synchronously on MainActor.
        #expect(!transport.canSendFavoriteNotification(to: fullPeerID))

        let didSend = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(didSend)
        let sentEvent = try #require(probe.sentEvents.first)
        let result = try decodeEmbeddedPayload(from: sentEvent, recipient: recipient)
        let privateMessage = try decodePrivateMessage(from: result.payload)
        #expect(privateMessage.content == "[UNFAVORITED]:\(sender.npub)")
        withExtendedLifetime(transport) {}
    }

    @Test("Favorite notification supports snapshotted npub override after removal")
    @MainActor
    func sendFavoriteNotificationWithOverrideDeliversWithoutStoredFavorite() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let storedRecipient = try NostrIdentity.generate()
        let overrideRecipient = try NostrIdentity.generate()
        let noiseKey = Data((104..<136).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        var favorites: [Data: FavoriteRelationship] = [
            noiseKey: FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: storedRecipient.npub,
                peerNickname: "Snapshotted",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                sendEvent: { probe.record(event: $0) }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        let snapshottedNpub = try #require(transport.favoriteNotificationNpub(for: fullPeerID))
        #expect(snapshottedNpub == storedRecipient.npub)

        // Delete the favorite entry before sending.
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        #expect(!transport.canSendFavoriteNotification(to: fullPeerID))
        #expect(transport.favoriteNotificationNpub(for: fullPeerID) == nil)

        // Snapshotted override still delivers [UNFAVORITED].
        transport.sendFavoriteNotification(to: fullPeerID, isFavorite: false, recipientNpubOverride: snapshottedNpub)
        let didSendFirst = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(didSendFirst)
        let firstResult = try decodeEmbeddedPayload(from: try #require(probe.sentEvents.first), recipient: storedRecipient)
        let firstPM = try decodePrivateMessage(from: firstResult.payload)
        #expect(firstPM.content == "[UNFAVORITED]:\(sender.npub)")

        // Explicit override also takes precedence when present.
        favorites[noiseKey] = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: storedRecipient.npub,
            peerNickname: "Snapshotted"
        )
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        transport.sendFavoriteNotification(to: fullPeerID, isFavorite: false, recipientNpubOverride: overrideRecipient.npub)
        let didSendSecond = await TestHelpers.waitUntil({ probe.sentEvents.count == 2 }, timeout: TestConstants.settleTimeout)
        try #require(didSendSecond)
        let secondResult = try decodeEmbeddedPayload(from: probe.sentEvents[1], recipient: overrideRecipient)
        let secondPM = try decodePrivateMessage(from: secondResult.payload)
        #expect(secondPM.content == "[UNFAVORITED]:\(sender.npub)")

        // Invalid non-nil override fails closed rather than falling back to live lookup.
        transport.sendFavoriteNotification(to: fullPeerID, isFavorite: false, recipientNpubOverride: "not-a-valid-npub")
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(probe.sentEvents.count == 2)

        // Verified supplemental route wins over a stale one-sided favorite npub.
        favorites[noiseKey] = FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: storedRecipient.npub,
            peerNickname: "Snapshotted",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 1),
            lastUpdated: Date(timeIntervalSince1970: 2)
        )
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        transport.updateAdditionalNostrRoutes([fullPeerID: overrideRecipient.publicKeyHex])
        #expect(transport.favoriteNotificationNpub(for: fullPeerID) == overrideRecipient.npub)
        withExtendedLifetime(transport) {}
    }

    @Test("Delivery ACK encodes delivered payload type")
    @MainActor
    func sendDeliveryAckEmitsDeliveredAck() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((128..<160).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Eve"
        )
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        transport.sendDeliveryAck(for: "ack-1", to: fullPeerID)

        let didSend = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(didSend)
        let sentEvent = try #require(probe.sentEvents.first)
        let result = try decodeEmbeddedPayload(from: sentEvent, recipient: recipient)

        #expect(result.payload.type == .delivered)
        #expect(String(data: result.payload.data, encoding: .utf8) == "ack-1")
        #expect(result.packet.recipientID == fullPeerID.toShort().routingData)
        #expect(result.packet.senderID == transport.senderPeerID.routingData)
    }

    @Test("Geohash private message registers pending gift wrap")
    @MainActor
    func sendPrivateMessageGeohashRegistersPendingGiftWrap() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        transport.sendPrivateMessageGeohash(
            content: "geo hello",
            toRecipientHex: recipient.publicKeyHex,
            from: sender,
            messageID: "geo-1"
        )

        let didSend = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(didSend)
        let event = try #require(probe.sentEvents.first)
        let result = try decodeEmbeddedPayload(from: event, recipient: recipient)
        let privateMessage = try decodePrivateMessage(from: result.payload)

        #expect(privateMessage.messageID == "geo-1")
        #expect(privateMessage.content == "geo hello")
        #expect(result.packet.recipientID == nil)
        #expect(probe.pendingGiftWrapIDs == [event.id])
        withExtendedLifetime(transport) {}
    }

    @Test("Geohash envelopes never carry the mesh peer ID")
    @MainActor
    func geohashEnvelopesNeverCarryMeshPeerID() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        // Even a transport that knows the mesh peer ID must not embed it
        // under a geohash identity: whoever receives the envelope (including
        // the automatic DELIVERED ack) could link that persona to the device.
        let meshPeerID = PeerID(str: "0123456789abcdef")
        let meshIDBytes = try #require(meshPeerID.routingData)
        transport.senderPeerID = meshPeerID

        transport.sendPrivateMessageGeohash(
            content: "geo hello",
            toRecipientHex: recipient.publicKeyHex,
            from: sender,
            messageID: "geo-pm"
        )
        transport.sendDeliveryAckGeohash(for: "geo-delivered", toRecipientHex: recipient.publicKeyHex, from: sender)
        transport.sendReadReceiptGeohash("geo-read", toRecipientHex: recipient.publicKeyHex, from: sender)

        // The PM goes out directly; the two acks share the pacer, so the
        // second leaves only once the queued throttle action runs.
        let sentFirst = await TestHelpers.waitUntil(
            { probe.sentEvents.count == 2 && probe.scheduledActionCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentFirst, "Expected the PM and the first paced ack")
        try #require(probe.runNextScheduledAction(), "Expected queued throttle action after first ack")
        let sentAll = await TestHelpers.waitUntil({ probe.sentEvents.count == 3 }, timeout: TestConstants.settleTimeout)
        try #require(sentAll, "Expected the second paced ack")

        let envelopes = try probe.sentEvents.map { try decodeEmbeddedPayload(from: $0, recipient: recipient) }
        #expect(Set(envelopes.map(\.payload.type)) == [.privateMessage, .delivered, .readReceipt])
        for envelope in envelopes {
            #expect(envelope.packet.recipientID == nil)
            #expect(envelope.packet.senderID.count == BinaryProtocol.senderIDSize)
            #expect(envelope.packet.senderID != meshIDBytes)
            #expect(envelope.packetData.range(of: meshIDBytes) == nil)
        }
        // Fresh random bytes per envelope, so the field can't tie two
        // envelopes (or two geohash identities) to one sender either.
        #expect(Set(envelopes.map(\.packet.senderID)).count == envelopes.count)
        withExtendedLifetime(transport) {}
    }

    @Test("Read receipt queue sends in order and waits for scheduler")
    @MainActor
    func readReceiptQueueThrottlesSequentially() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((160..<192).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Frank"
        )
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        let first = ReadReceipt(originalMessageID: "read-1", readerID: transport.myPeerID, readerNickname: "Me")
        let second = ReadReceipt(originalMessageID: "read-2", readerID: transport.myPeerID, readerNickname: "Me")

        transport.sendReadReceipt(first, to: fullPeerID)
        transport.sendReadReceipt(second, to: fullPeerID)

        let readReceiptTimeout = TestConstants.settleTimeout
        let sentFirst = await TestHelpers.waitUntil({ probe.sentEvents.count >= 1 }, timeout: readReceiptTimeout)
        try #require(sentFirst, "Expected first queued read receipt event")
        let scheduledThrottle = await TestHelpers.waitUntil({ probe.scheduledActionCount == 1 }, timeout: readReceiptTimeout)
        try #require(scheduledThrottle, "Expected queued throttle action after first read receipt")
        let firstEvent = try #require(probe.sentEvents.first, "Expected first queued read receipt event")
        let firstPayload = try decodeEmbeddedPayload(from: firstEvent, recipient: recipient).payload
        #expect(firstPayload.type == .readReceipt)
        #expect(String(data: firstPayload.data, encoding: .utf8) == "read-1")

        try #require(probe.runNextScheduledAction(), "Expected queued throttle action after first read receipt")

        let sentSecond = await TestHelpers.waitUntil({ probe.sentEvents.count >= 2 }, timeout: readReceiptTimeout)
        try #require(sentSecond, "Expected second read receipt after running throttle action")
        let secondEvent = try #require(probe.sentEvents.last, "Expected second queued read receipt event")
        let secondPayload = try decodeEmbeddedPayload(from: secondEvent, recipient: recipient).payload
        #expect(secondPayload.type == .readReceipt)
        #expect(String(data: secondPayload.data, encoding: .utf8) == "read-2")
        withExtendedLifetime(transport) {}
    }

    @Test("Read receipts past the ack queue cap are all sent")
    @MainActor
    func readReceiptsPastAckCapAreAllSent() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((160..<192).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Frank"
        )
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        // Opening a chat with many unread messages queues one READ per message.
        let receiptCount = 300
        for index in 0..<receiptCount {
            let receipt = ReadReceipt(originalMessageID: "read-\(index)", readerID: transport.myPeerID, readerNickname: "Me")
            transport.sendReadReceipt(receipt, to: fullPeerID)
        }
        for _ in 1..<receiptCount {
            let scheduled = await TestHelpers.waitUntil({ probe.scheduledActionCount > 0 })
            try #require(scheduled, "Expected the pacer to schedule the next queued READ")
            probe.runNextScheduledAction()
        }

        let allSent = await TestHelpers.waitUntil({ probe.sentEvents.count == receiptCount })
        #expect(allSent)
        let sentIDs = try Set(probe.sentEvents.map { event in
            let payload = try decodeEmbeddedPayload(from: event, recipient: recipient).payload
            return String(data: payload.data, encoding: .utf8)
        })
        #expect(sentIDs == Set((0..<receiptCount).map { "read-\($0)" }))
        withExtendedLifetime(transport) {}
    }

    @Test("Ack pacer drops the oldest DELIVERED ack at the cap and keeps READ receipts")
    func ackPacerEvictsDeliveredAcksBeforeReadReceipts() {
        let order = ackSendOrder { enqueue in
            enqueue(0, true)
            for index in 1...200 { enqueue(index, false) }
            for index in 201...299 { enqueue(index, true) }
        }

        // 256 acks wait behind the one in flight. The 43 extra DELIVERED acks
        // evict the oldest DELIVERED ones (201...243), never a READ.
        #expect(order == [0] + Array(1...200) + Array(244...299))
    }

    @Test("Ack pacer drops a new DELIVERED ack when only READ receipts wait at the cap")
    func ackPacerDropsNewDeliveredAckWhenOnlyReadsWait() {
        let order = ackSendOrder { enqueue in
            enqueue(0, false)
            for index in 1...256 { enqueue(index, false) }
            enqueue(999, true)
        }

        #expect(order == Array(0...256))
    }

    @Test("Ack pacer holds at most 2048 waiting READ receipts")
    func ackPacerCapsWaitingReadReceipts() {
        let order = ackSendOrder { enqueue in
            for index in 0...2100 { enqueue(index, false) }
        }

        // Ack 0 is in flight, so 1...2048 wait behind it.
        #expect(order == Array(0...2048))
    }

    /// Enqueues `(index, evictable)` acks while the first one is in flight,
    /// then steps the pacer until it is idle and returns the send order.
    private func ackSendOrder(_ fill: ((Int, Bool) -> Void) -> Void) -> [Int] {
        let probe = NostrTransportProbe()
        let recorder = AckOrderRecorder()
        let pacer = NostrTransport.AckPacer { delay, action in
            probe.enqueueScheduledAction(delay: delay, action: action)
        }

        fill { index, evictable in
            pacer.enqueue(evictable: evictable) { recorder.record(index) }
        }
        // currentGeneration() syncs on the pacer queue, so each call waits
        // for the enqueue or scheduled step before it.
        _ = pacer.currentGeneration()
        while probe.runNextScheduledAction() {
            _ = pacer.currentGeneration()
        }
        return recorder.order
    }

    // These thread-safety tests must hammer from the dispatch pool
    // (concurrentPerform), NOT a task group: transport calls block in
    // queue.sync, and a 100-task group runs them on the Swift Concurrency
    // cooperative pool — one thread per core, just 3 on CI runners. Parking
    // every cooperative thread in a blocking sync violates the forward
    // progress contract and wedged dispatch on the CI runners' macOS,
    // deadlocking the whole app suite into the 15-minute job timeout
    // (watchdog stacks: NostrTransport.isPeerReachable syncs holding all
    // pool threads). Blocking is legal on dispatch worker threads.
    @Test("Concurrent read receipt enqueue does not crash")
    @MainActor
    func concurrentReadReceiptEnqueue() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies()
        )
        let iterations = 100

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                DispatchQueue.concurrentPerform(iterations: iterations) { i in
                    let receipt = ReadReceipt(
                        originalMessageID: UUID().uuidString,
                        readerID: PeerID(str: String(format: "%016x", i)),
                        readerNickname: "Reader\(i)"
                    )
                    let peerID = PeerID(str: String(format: "%016x", i))
                    transport.sendReadReceipt(receipt, to: peerID)
                }
                continuation.resume()
            }
        }
        withExtendedLifetime(transport) {}
    }

    @Test("isPeerReachable is thread safe")
    @MainActor
    func isPeerReachableThreadSafety() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies()
        )
        let iterations = 100

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                DispatchQueue.concurrentPerform(iterations: iterations) { i in
                    let peerID = PeerID(str: String(format: "%016x", i))
                    #expect(transport.isPeerReachable(peerID) == false)
                }
                continuation.resume()
            }
        }
        withExtendedLifetime(transport) {}
    }

    @Test("Standard NIP-17 plaintext DM pins rumor timestamp across retries, clears on OK, and sends self-copy")
    @MainActor
    func standardNIP17PlaintextRetryPinningAndSelfCopy() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((160..<192).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "DamusUser"
        )
        let interopStore = NostrPeerInteropStore()
        interopStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: recipient.publicKeyHex)

        let probe = NostrTransportProbe()
        var relayAccepts = false
        var results: [(String, PeerID, Bool)] = []

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                sendEventImmediately: { event, completion in
                    probe.record(event: event)
                    completion(relayAccepts)
                },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: interopStore
            )
        )
        transport.shouldPublishMultiDeviceSelfCopies = { true }
        transport.onPrivateMessageSendResult = { mid, pid, ok in
            results.append((mid, pid, ok))
        }

        // Attempt 1: relay rejects -> rumorCreatedAt stays pinned, no self-copy sent.
        transport.sendPrivateMessage("hello nip17", to: peerID, recipientNickname: "DamusUser", messageID: "nip17-msg-1")
        let sentFirst = await TestHelpers.waitUntil({ results.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(sentFirst)
        try #require(results.count >= 1)
        #expect(results[0].2 == false)
        #expect(probe.sentEvents.count == 1)

        // Attempt 2: relay accepts -> same rumorCreatedAt + self-copy dispatched to sender.
        relayAccepts = true
        transport.sendPrivateMessage("hello nip17", to: peerID, recipientNickname: "DamusUser", messageID: "nip17-msg-1")
        let sentSecondAndSelfCopy = await TestHelpers.waitUntil(
            { results.count == 2 && probe.sentEvents.count == 3 },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentSecondAndSelfCopy)
        try #require(results.count >= 2)
        try #require(probe.sentEvents.count >= 3)
        #expect(results[1].2 == true)

        let firstDecrypted = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: probe.sentEvents[0],
            recipientIdentity: recipient
        )
        let secondDecrypted = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: probe.sentEvents[1],
            recipientIdentity: recipient
        )
        #expect(firstDecrypted.content == "hello nip17")
        #expect(secondDecrypted.content == "hello nip17")
        #expect(firstDecrypted.timestamp == secondDecrypted.timestamp)
        #expect(firstDecrypted.rumorID == secondDecrypted.rumorID)

        let selfCopyDecrypted = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: probe.sentEvents[2],
            recipientIdentity: sender
        )
        #expect(selfCopyDecrypted.content == "hello nip17")
        #expect(selfCopyDecrypted.originalMessageID == "nip17-msg-1")
        #expect(selfCopyDecrypted.selfCopyPeerWireMode == .standardNIP17Plaintext)
        #expect(selfCopyDecrypted.firstPeerRecipientPubkey(excluding: sender.publicKeyHex) == recipient.publicKeyHex)

        // Read receipts and delivery acks must be suppressed for standard NIP-17 plaintext peers.
        transport.sendDeliveryAck(for: "nip17-msg-1", to: peerID)
        transport.sendReadReceipt(ReadReceipt(originalMessageID: "nip17-msg-1", readerID: PeerID(str: "0123456789abcdef"), readerNickname: "Me"), to: peerID)
        while probe.runNextScheduledAction() {}
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(probe.sentEvents.count == 3)
        withExtendedLifetime(transport) {}
    }

    @Test("Standard NIP-17 rumor timestamp cache evicts only the oldest entry past 256 in-flight messages")
    @MainActor
    func standardNIP17RumorTimestampCacheEvictsOldestInsteadOfWipingAll() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((192..<224).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "OfflinePeer"
        )
        let interopStore = NostrPeerInteropStore()
        interopStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: recipient.publicKeyHex)

        let probe = NostrTransportProbe()
        var resultsCount = 0
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                sendEventImmediately: { event, completion in
                    probe.record(event: event)
                    completion(false)
                },
                scheduleAfter: { delay, action in
                    probe.enqueueScheduledAction(delay: delay, action: action)
                },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: interopStore
            )
        )
        transport.shouldPublishMultiDeviceSelfCopies = { false }
        transport.onPrivateMessageSendResult = { _, _, _ in
            resultsCount += 1
        }

        // Insert entry #0 first so it is deterministically the oldest FIFO entry.
        transport.sendPrivateMessage("msg-0", to: peerID, recipientNickname: "OfflinePeer", messageID: "bulk-0")
        try #require(await TestHelpers.waitUntil({ resultsCount == 1 }, timeout: TestConstants.settleTimeout))
        let initialOldestEvent = try #require(probe.sentEvents.last)

        // Fill entries #1..#254 concurrently, then #255 so its event is captured deterministically.
        for idx in 1..<255 {
            transport.sendPrivateMessage("msg-\(idx)", to: peerID, recipientNickname: "OfflinePeer", messageID: "bulk-\(idx)")
        }
        try #require(await TestHelpers.waitUntil({ resultsCount == 255 }, timeout: TestConstants.settleTimeout))

        transport.sendPrivateMessage("msg-255", to: peerID, recipientNickname: "OfflinePeer", messageID: "bulk-255")
        try #require(await TestHelpers.waitUntil({ resultsCount == 256 }, timeout: TestConstants.settleTimeout))
        let initialRecentEvent = try #require(probe.sentEvents.last)

        // Entry #256 exceeds capacity (256) and must evict only `bulk-0`, keeping `bulk-255` pinned.
        transport.sendPrivateMessage("msg-256", to: peerID, recipientNickname: "OfflinePeer", messageID: "bulk-256")
        try #require(await TestHelpers.waitUntil({ resultsCount == 257 }, timeout: TestConstants.settleTimeout))

        // Advance past NIP-01's 1-second integer `created_at` granularity before retrying.
        try await Task.sleep(nanoseconds: 1_100_000_000)

        transport.sendPrivateMessage("msg-255", to: peerID, recipientNickname: "OfflinePeer", messageID: "bulk-255")
        try #require(await TestHelpers.waitUntil({ resultsCount == 258 }, timeout: TestConstants.settleTimeout))
        let retriedRecentEvent = try #require(probe.sentEvents.last)

        transport.sendPrivateMessage("msg-0", to: peerID, recipientNickname: "OfflinePeer", messageID: "bulk-0")
        try #require(await TestHelpers.waitUntil({ resultsCount == 259 }, timeout: TestConstants.settleTimeout))
        let retriedOldestEvent = try #require(probe.sentEvents.last)

        let firstRecent = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: initialRecentEvent,
            recipientIdentity: recipient
        )
        let retryRecent = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: retriedRecentEvent,
            recipientIdentity: recipient
        )
        #expect(firstRecent.content == "msg-255")
        #expect(retryRecent.content == "msg-255")
        #expect(firstRecent.rumorID == retryRecent.rumorID)

        let firstOldest = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: initialOldestEvent,
            recipientIdentity: recipient
        )
        let retryOldest = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: retriedOldestEvent,
            recipientIdentity: recipient
        )
        #expect(firstOldest.content == "msg-0")
        #expect(retryOldest.content == "msg-0")
        #expect(firstOldest.rumorID != retryOldest.rumorID)
        withExtendedLifetime(transport) {}
    }

    @Test("Group message, invite, key update, and confirmed group send encode and verify relay OK")
    @MainActor
    func groupMessageAndStateSendsOverNostr() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((192..<224).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "GroupPeer"
        )
        let probe = NostrTransportProbe()
        var relayAccepts = true

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                sendEventImmediately: { event, completion in
                    probe.record(event: event)
                    completion(relayAccepts)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        #expect(transport.hasConnectedDMRelay)
        #expect(transport.canDeliverSecurely(to: peerID))

        let groupPayload = Data("sealed-group-envelope".utf8)
        let invitePayload = Data("sealed-group-invite".utf8)
        let keyUpdatePayload = Data("sealed-group-key-update".utf8)

        transport.sendGroupMessage(groupPayload, to: peerID)
        transport.sendGroupMessage(groupPayload, toPubkeyHex: "  \(recipient.publicKeyHex.uppercased()) \n")
        transport.sendGroupInvite(invitePayload, to: peerID)
        transport.sendGroupInvite(invitePayload, toPubkeyHex: recipient.publicKeyHex)
        transport.sendGroupKeyUpdate(keyUpdatePayload, to: peerID)
        transport.sendGroupKeyUpdate(keyUpdatePayload, toPubkeyHex: recipient.publicKeyHex)
        // Invalid hex must silently drop without sending.
        transport.sendGroupMessage(groupPayload, toPubkeyHex: "bad-hex")
        transport.sendGroupInvite(invitePayload, toPubkeyHex: "bad-hex")

        let allSixSent = await TestHelpers.waitUntil({ probe.sentEvents.count == 6 }, timeout: TestConstants.settleTimeout)
        try #require(allSixSent)

        // Confirmed group send: valid hex + relay OK -> true.
        var confirmedResults: [Bool] = []
        transport.sendGroupPacketConfirmed(groupPayload, toPubkeyHex: recipient.publicKeyHex) { ok in
            confirmedResults.append(ok)
        }
        let confirmedOK = await TestHelpers.waitUntil({ confirmedResults.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(confirmedOK)
        try #require(confirmedResults.count >= 1)
        #expect(confirmedResults[0] == true)

        // Confirmed group send: relay rejects -> false.
        relayAccepts = false
        transport.sendGroupPacketConfirmed(groupPayload, toPubkeyHex: recipient.publicKeyHex) { ok in
            confirmedResults.append(ok)
        }
        let confirmedFail = await TestHelpers.waitUntil({ confirmedResults.count == 2 }, timeout: TestConstants.settleTimeout)
        try #require(confirmedFail)
        try #require(confirmedResults.count >= 2)
        #expect(confirmedResults[1] == false)

        // Confirmed group send: invalid hex -> false immediately.
        transport.sendGroupPacketConfirmed(groupPayload, toPubkeyHex: "short") { ok in
            confirmedResults.append(ok)
        }
        let confirmedInvalid = await TestHelpers.waitUntil({ confirmedResults.count == 3 }, timeout: TestConstants.settleTimeout)
        try #require(confirmedInvalid)
        try #require(confirmedResults.count >= 3)
        #expect(confirmedResults[2] == false)
        withExtendedLifetime(transport) {}
    }

    @Test("Friend invite acceptance and confirmed GeoDM wrap, register pending IDs, and report relay OK")
    @MainActor
    func friendInviteAcceptanceAndConfirmedGeoDM() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((224..<256).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Inviter"
        )
        let probe = NostrTransportProbe()
        var relayAccepts = true

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                sendEventImmediately: { event, completion in
                    probe.record(event: event)
                    completion(relayAccepts)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        transport.sendFriendInviteAcceptance(to: peerID, payload: "[FAVORITED]:signed-bundle")
        let inviteSent = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(inviteSent)
        let inviteEvent = try #require(probe.sentEvents.first)
        let inviteResult = try decodeEmbeddedPayload(from: inviteEvent, recipient: recipient)
        let invitePM = try decodePrivateMessage(from: inviteResult.payload)
        #expect(invitePM.content == "[FAVORITED]:signed-bundle")

        // Confirmed GeoDM: empty hex -> false; valid hex -> true + registers pending gift wrap.
        var geoResults: [Bool] = []
        transport.sendPrivateMessageGeohashConfirmed(
            content: "geo ping",
            toRecipientHex: "",
            from: sender,
            messageID: "geo-empty"
        ) { ok in
            geoResults.append(ok)
        }
        transport.sendPrivateMessageGeohashConfirmed(
            content: "geo ping",
            toRecipientHex: recipient.publicKeyHex,
            from: sender,
            messageID: "geo-ok"
        ) { ok in
            geoResults.append(ok)
        }
        let geoDone = await TestHelpers.waitUntil({ geoResults.count == 2 }, timeout: TestConstants.settleTimeout)
        try #require(geoDone)
        #expect(geoResults == [false, true])
        try #require(probe.sentEvents.count == 2)
        #expect(probe.pendingGiftWrapIDs.contains(probe.sentEvents[1].id))

        relayAccepts = false
        transport.sendPrivateMessageGeohashConfirmed(
            content: "geo fail",
            toRecipientHex: recipient.publicKeyHex,
            from: sender,
            messageID: "geo-fail"
        ) { ok in
            geoResults.append(ok)
        }
        let geoFailDone = await TestHelpers.waitUntil({ geoResults.count == 3 }, timeout: TestConstants.settleTimeout)
        try #require(geoFailDone)
        try #require(geoResults.count >= 3)
        #expect(geoResults[2] == false)
        withExtendedLifetime(transport) {}
    }

    @Test("BitChat PM triggers multi-device self-copy when linked devices are enabled")
    @MainActor
    func bitchatPMDispatchesMultiDeviceSelfCopyWhenEnabled() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((10..<42).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "LinkedPeer"
        )
        let probe = NostrTransportProbe()
        var pmResults: [Bool] = []

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                sendEventImmediately: { event, completion in
                    probe.record(event: event)
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")
        transport.shouldPublishMultiDeviceSelfCopies = { true }
        transport.onPrivateMessageSendResult = { _, _, ok in pmResults.append(ok) }

        transport.sendPrivateMessage("sync me", to: peerID, recipientNickname: "LinkedPeer", messageID: "sync-pm-1")
        let done = await TestHelpers.waitUntil(
            { pmResults == [true] && probe.sentEvents.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(done)
        try #require(probe.sentEvents.count == 2)

        let selfCopy = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: probe.sentEvents[1],
            recipientIdentity: sender
        )
        #expect(selfCopy.content == "sync me")
        #expect(selfCopy.originalMessageID == "sync-pm-1")
        #expect(selfCopy.firstPeerRecipientPubkey(excluding: sender.publicKeyHex) == recipient.publicKeyHex)
        #expect(probe.pendingGiftWrapIDs.contains(probe.sentEvents[1].id))
        withExtendedLifetime(transport) {}
    }

    @MainActor
    private func makeDependencies(
        notificationCenter: NotificationCenter = NotificationCenter(),
        loadFavorites: @escaping @MainActor () -> [Data: FavoriteRelationship] = { [:] },
        favoriteStatusForNoiseKey: @escaping @MainActor (Data) -> FavoriteRelationship? = { _ in nil },
        favoriteStatusForPeerID: @escaping @MainActor (PeerID) -> FavoriteRelationship? = { _ in nil },
        currentIdentity: @escaping @MainActor () throws -> NostrIdentity? = { nil },
        registerPendingGiftWrap: @escaping @MainActor (String) -> Void = { _ in },
        sendEvent: @escaping @MainActor @Sendable (NostrEvent) -> Void = { _ in },
        scheduleAfter: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = { _, _ in },
        relayConnectivity: @escaping @MainActor () -> AnyPublisher<Bool, Never> = { Just(false).eraseToAnyPublisher() }
    ) -> NostrTransport.Dependencies {
        NostrTransport.Dependencies(
            notificationCenter: notificationCenter,
            loadFavorites: loadFavorites,
            favoriteStatusForNoiseKey: favoriteStatusForNoiseKey,
            favoriteStatusForPeerID: favoriteStatusForPeerID,
            currentIdentity: currentIdentity,
            registerPendingGiftWrap: registerPendingGiftWrap,
            sendEvent: sendEvent,
            scheduleAfter: scheduleAfter,
            relayConnectivity: relayConnectivity,
            peerInteropStore: NostrPeerInteropStore()
        )
    }

    private func makeRelationship(
        peerNoisePublicKey: Data,
        peerNostrPublicKey: String?,
        peerNickname: String
    ) -> FavoriteRelationship {
        FavoriteRelationship(
            peerNoisePublicKey: peerNoisePublicKey,
            peerNostrPublicKey: peerNostrPublicKey,
            peerNickname: peerNickname,
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 1),
            lastUpdated: Date(timeIntervalSince1970: 2)
        )
    }

    @Test
    func nativeVirtualAccountPacketsOmitMeshIdentifiers() throws {
        let virtualPeer = PeerID(nostr_: String(repeating: "a", count: 64))
        let myPeer = PeerID(str: "aabbccddeeff1122")
        let pm = NostrEmbeddedBitChat.encodePMForNostr(
            content: "hello", messageID: "account", recipientPeerID: virtualPeer, senderPeerID: myPeer
        )
        let ack = NostrEmbeddedBitChat.encodeAckForNostr(
            type: .readReceipt, messageID: "account", recipientPeerID: virtualPeer, senderPeerID: myPeer
        )
        for encoded in [pm, ack] {
            let wrapped = try #require(encoded)
            let bytes = try #require(Base64URLCoding.decode(String(wrapped.dropFirst("bitchat1:".count))))
            let packet = try #require(BitchatPacket.from(bytes))
            #expect(packet.recipientID == nil)
            #expect(packet.senderID != myPeer.routingData)
        }
    }

    private func decodeEmbeddedPayload(
        from event: NostrEvent,
        recipient: NostrIdentity
    ) throws -> (packet: BitchatPacket, payload: NoisePayload, senderPubkey: String, packetData: Data) {
        let (content, senderPubkey, _) = try NostrProtocol.decryptPrivateMessage(
            giftWrap: event,
            recipientIdentity: recipient
        )
        guard content.hasPrefix("bitchat1:") else {
            throw NostrTransportTestError.invalidEmbeddedContent
        }
        let encoded = String(content.dropFirst("bitchat1:".count))
        guard let packetData = base64URLDecode(encoded),
              let packet = BitchatPacket.from(packetData),
              let payload = NoisePayload.decode(packet.payload) else {
            throw NostrTransportTestError.invalidPacket
        }
        return (packet, payload, senderPubkey, packetData)
    }

    private func decodePrivateMessage(from payload: NoisePayload) throws -> PrivateMessagePacket {
        guard payload.type == .privateMessage,
              let message = PrivateMessagePacket.decode(from: payload.data) else {
            throw NostrTransportTestError.invalidPrivateMessage
        }
        return message
    }

    @Test("Verified DM route survives an empty or one-sided favorite address", arguments: [true, false])
    @MainActor
    func favoriteWithoutAuthorizedAddressUsesAdditionalDirectNostrRoute(emptyAddress: Bool) async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((40..<72).map(UInt8.init))
        let fullPeerID = PeerID(hexData: noiseKey)
        let relationship = FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: emptyAddress ? "   " : sender.npub,
            peerNickname: "Lulu",
            isFavorite: true,
            theyFavoritedUs: emptyAddress,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        let probe = NostrTransportProbe()
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: makeDependencies(
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) }
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")
        let routes = [fullPeerID: recipient.publicKeyHex]
        #expect(transport.updateAdditionalNostrRoutes(routes) == [fullPeerID.toShort()])
        #expect(transport.updateAdditionalNostrRoutes(routes).isEmpty)

        transport.sendPrivateMessage("like bad man", to: fullPeerID, recipientNickname: "Lulu", messageID: "pm-fallback-1")

        let sent = await TestHelpers.waitUntil({ probe.sentEvents.count == 1 }, timeout: TestConstants.settleTimeout)
        try #require(sent)
        let sentEvent = try #require(probe.sentEvents.first)
        let result = try decodeEmbeddedPayload(from: sentEvent, recipient: recipient)
        let pm = try decodePrivateMessage(from: result.payload)
        #expect(pm.messageID == "pm-fallback-1")
        #expect(pm.content == "like bad man")
        withExtendedLifetime(transport) {}
    }

    @Test("sendFavoriteNotification drops send when active identity changes before signing")
    @MainActor
    func sendFavoriteNotification_dropsWhenIdentityChangesBeforeSigning() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let originalSender = try NostrIdentity.generate()
        let restoredSender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xD2, count: 32)
        let peerID = PeerID(hexData: noiseKey)
        let probe = NostrTransportProbe()
        var activeSender = originalSender

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { activeSender },
                registerPendingGiftWrap: probe.recordPendingGiftWrap(id:),
                sendEvent: { probe.record(event: $0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")

        // Switch the active identity before the queued MainActor task signs the event.
        transport.sendFavoriteNotification(
            to: peerID,
            isFavorite: true,
            recipientNpubOverride: recipient.npub,
            expectedSenderPubkeyHex: originalSender.publicKeyHex
        )
        activeSender = restoredSender

        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(probe.sentEvents.isEmpty)
        withExtendedLifetime(transport) {}
    }
}

private enum NostrTransportTestError: Error {
    case invalidEmbeddedContent
    case invalidPacket
    case invalidPrivateMessage
}

private func base64URLDecode(_ string: String) -> Data? {
    var candidate = string
    let padding = (4 - (candidate.count % 4)) % 4
    if padding > 0 {
        candidate += String(repeating: "=", count: padding)
    }
    candidate = candidate
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    return Data(base64Encoded: candidate)
}

private final class NostrTransportProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var sentEventsStorage: [NostrEvent] = []
    private var pendingGiftWrapIDsStorage: [String] = []
    private var scheduledActionsStorage: [(@Sendable () -> Void)] = []

    var sentEvents: [NostrEvent] {
        lock.lock()
        defer { lock.unlock() }
        return sentEventsStorage
    }

    var pendingGiftWrapIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return pendingGiftWrapIDsStorage
    }

    var scheduledActionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduledActionsStorage.count
    }

    func record(event: NostrEvent) {
        lock.lock()
        sentEventsStorage.append(event)
        lock.unlock()
    }

    func recordPendingGiftWrap(id: String) {
        lock.lock()
        pendingGiftWrapIDsStorage.append(id)
        lock.unlock()
    }

    func enqueueScheduledAction(delay: TimeInterval, action: @escaping @Sendable () -> Void) {
        _ = delay
        lock.lock()
        scheduledActionsStorage.append(action)
        lock.unlock()
    }

    @discardableResult
    func runNextScheduledAction() -> Bool {
        let action: (@Sendable () -> Void)?
        lock.lock()
        action = scheduledActionsStorage.isEmpty ? nil : scheduledActionsStorage.removeFirst()
        lock.unlock()
        guard let action else { return false }
        action()
        return true
    }
}

private final class AckOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var orderStorage: [Int] = []

    var order: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return orderStorage
    }

    func record(_ index: Int) {
        lock.lock()
        orderStorage.append(index)
        lock.unlock()
    }
}
