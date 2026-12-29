//
// NostrTransportTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import os
import Testing
import BitFoundation
import Tor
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

    /// A burst of acks to one identity must not delay or drop another
    /// identity's acks: that timing would show both are on one device.
    @Test("Ack pacer paces each identity lane on its own")
    func ackPacerKeepsIdentityLanesApart() {
        let probe = NostrTransportProbe()
        let recorder = AckOrderRecorder()
        let pacer = NostrTransport.AckPacer { delay, action in
            probe.enqueueScheduledAction(delay: delay, action: action)
        }

        for index in 0..<300 {
            pacer.enqueue(lane: "location", evictable: true) { recorder.record(index) }
        }
        pacer.enqueue(lane: "account", evictable: true) { recorder.record(1000) }
        _ = pacer.currentGeneration()
        // The account ack goes out at once, not behind the location burst.
        #expect(recorder.order == [0, 1000])

        while probe.runNextScheduledAction() {
            _ = pacer.currentGeneration()
        }
        // The full location lane evicted only its own oldest DELIVERED acks.
        #expect(recorder.order == [0, 1000] + Array(44..<300))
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
        transport.shouldPublishMultiDeviceSelfCopies = { _ in true }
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
        transport.shouldPublishMultiDeviceSelfCopies = { _ in false }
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
        transport.shouldPublishMultiDeviceSelfCopies = { _ in true }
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

    @Test("Multi-device self-copy passes destination PeerID and suppresses per-peer across both wire modes and mid-flight policy changes")
    @MainActor
    func multiDeviceSelfCopyChecksDestinationPeerIDAcrossBothWireModes() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let allowedRecipient = try NostrIdentity.generate()
        let suppressedRecipient = try NostrIdentity.generate()
        let nip17SuppressedRecipient = try NostrIdentity.generate()

        let allowedNoiseKey = Data((50..<82).map(UInt8.init))
        let suppressedNoiseKey = Data((90..<122).map(UInt8.init))
        let nip17SuppressedNoiseKey = Data((130..<162).map(UInt8.init))

        let allowedPeerID = PeerID(hexData: allowedNoiseKey)
        let suppressedPeerID = PeerID(hexData: suppressedNoiseKey)
        let nip17SuppressedPeerID = PeerID(hexData: nip17SuppressedNoiseKey)

        let relationships: [Data: FavoriteRelationship] = [
            allowedNoiseKey: makeRelationship(
                peerNoisePublicKey: allowedNoiseKey,
                peerNostrPublicKey: allowedRecipient.npub,
                peerNickname: "Allowed"
            ),
            suppressedNoiseKey: makeRelationship(
                peerNoisePublicKey: suppressedNoiseKey,
                peerNostrPublicKey: suppressedRecipient.npub,
                peerNickname: "EphemeralBitChat"
            ),
            nip17SuppressedNoiseKey: makeRelationship(
                peerNoisePublicKey: nip17SuppressedNoiseKey,
                peerNostrPublicKey: nip17SuppressedRecipient.npub,
                peerNickname: "EphemeralNIP17"
            )
        ]

        let interopStore = NostrPeerInteropStore()
        interopStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: nip17SuppressedRecipient.publicKeyHex)

        let probe = NostrTransportProbe()
        var checkedPeers: [PeerID] = []
        let confirmedResults = OSAllocatedUnfairLock(initialState: [Bool]())
        var allowSyncForAllowedPeer = false

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { relationships },
                favoriteStatusForNoiseKey: { relationships[$0] },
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
                peerInteropStore: interopStore
            )
        )
        transport.senderPeerID = PeerID(str: "0123456789abcdef")
        transport.shouldPublishMultiDeviceSelfCopies = { peerID in
            checkedPeers.append(peerID)
            if peerID == allowedPeerID {
                return allowSyncForAllowedPeer
            }
            return false
        }

        // 1. Suppressed BitChat peer publishes only recipient wrap (0 self-copies).
        transport.sendPrivateMessageConfirmed(
            "secret-bitchat",
            to: suppressedPeerID,
            messageID: "sup-bitchat-1",
            timestamp: nil
        ) { accepted, _ in
            confirmedResults.withLock { $0.append(accepted) }
        }
        let step1 = await TestHelpers.waitUntil(
            { confirmedResults.withLock { $0.count == 1 } && !checkedPeers.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        try #require(step1)
        #expect(checkedPeers == [suppressedPeerID])
        #expect(probe.sentEvents.count == 1)

        // 2. Suppressed NIP-17 plaintext peer also receives peerID and publishes 0 self-copies.
        transport.sendPrivateMessageConfirmed(
            "secret-nip17",
            to: nip17SuppressedPeerID,
            messageID: "sup-nip17-1",
            timestamp: nil
        ) { accepted, _ in
            confirmedResults.withLock { $0.append(accepted) }
        }
        let step2 = await TestHelpers.waitUntil(
            { confirmedResults.withLock { $0.count == 2 } && checkedPeers.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(step2)
        #expect(checkedPeers == [suppressedPeerID, nip17SuppressedPeerID])
        #expect(probe.sentEvents.count == 2)

        // 3. Policy flips to disallowed while self-copy gift wrap seals off-main -> dropped before dispatch.
        allowSyncForAllowedPeer = true
        transport.shouldPublishMultiDeviceSelfCopies = { peerID in
            checkedPeers.append(peerID)
            guard peerID == allowedPeerID, allowSyncForAllowedPeer else { return false }
            allowSyncForAllowedPeer = false
            return true
        }
        transport.sendPrivateMessageConfirmed(
            "midflight-cancelled",
            to: allowedPeerID,
            messageID: "allowed-midflight",
            timestamp: nil
        ) { accepted, _ in
            confirmedResults.withLock { $0.append(accepted) }
        }
        let step3 = await TestHelpers.waitUntil(
            { confirmedResults.withLock { $0.count == 3 } && checkedPeers.count == 4 },
            timeout: TestConstants.settleTimeout
        )
        try #require(step3)
        #expect(checkedPeers == [suppressedPeerID, nip17SuppressedPeerID, allowedPeerID, allowedPeerID])
        #expect(probe.sentEvents.count == 3)

        // 4. Allowed peer with stable permission publishes both recipient wrap and self-copy.
        transport.shouldPublishMultiDeviceSelfCopies = { peerID in
            checkedPeers.append(peerID)
            return peerID == allowedPeerID
        }
        transport.sendPrivateMessageConfirmed(
            "allowed-sync",
            to: allowedPeerID,
            messageID: "allowed-1",
            timestamp: nil
        ) { accepted, _ in
            confirmedResults.withLock { $0.append(accepted) }
        }
        let step4 = await TestHelpers.waitUntil(
            { confirmedResults.withLock { $0 == [true, true, true, true] } && probe.sentEvents.count == 5 },
            timeout: TestConstants.settleTimeout
        )
        try #require(step4)
        let selfCopy = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: probe.sentEvents[4],
            recipientIdentity: sender
        )
        #expect(selfCopy.content == "allowed-sync")
        #expect(selfCopy.originalMessageID == "allowed-1")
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

    @Test("Account-identity DELIVERED and READ ACKs route on .nostrDM while derived geohash identities stay on .nostrGeo")
    @MainActor
    func accountIdentityAcksRouteOnStandingDMPoolAndPreserveGeohashIsolation() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let accountIdentity = try NostrIdentity.generate()
        let geoIdentity = try NostrIdentity.generate()
        let unmappedGeoIdentity = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()

        let dispatched = OSAllocatedUnfairLock(initialState: [(event: NostrEvent, context: TorURLSession.IsolationContext)]())
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { accountIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore(),
                sendEventIsolated: { event, ctx in
                    dispatched.withLock { $0.append((event, ctx)) }
                },
                sendEventImmediatelyIsolated: { event, ctx, completion in
                    dispatched.withLock { $0.append((event, ctx)) }
                    completion(true)
                },
                geohashForIdentity: { id in
                    id.publicKeyHex.lowercased() == geoIdentity.publicKeyHex.lowercased() ? "9q8yy" : nil
                }
            )
        )

        transport.sendDeliveryAckGeohash(for: "acct-del-1", toRecipientHex: recipient.publicKeyHex, from: accountIdentity)
        transport.sendReadReceiptGeohash("acct-read-1", toRecipientHex: recipient.publicKeyHex, from: accountIdentity)
        transport.sendDeliveryAckGeohash(for: "geo-del-1", toRecipientHex: recipient.publicKeyHex, from: geoIdentity)
        transport.sendReadReceiptGeohash("geo-read-1", toRecipientHex: recipient.publicKeyHex, from: geoIdentity)
        transport.sendPrivateMessageGeohash(content: "geo pm", toRecipientHex: recipient.publicKeyHex, from: geoIdentity, messageID: "geo-pm-1")
        let confirmed = OSAllocatedUnfairLock(initialState: false)
        transport.sendPrivateMessageGeohashConfirmed(
            content: "geo pm confirmed",
            toRecipientHex: recipient.publicKeyHex,
            from: geoIdentity,
            messageID: "geo-pm-2"
        ) { ok in
            confirmed.withLock { $0 = ok }
        }
        transport.sendDeliveryAckGeohash(for: "unmapped-del-1", toRecipientHex: recipient.publicKeyHex, from: unmappedGeoIdentity)
        transport.sendReadReceiptGeohash("unmapped-read-1", toRecipientHex: recipient.publicKeyHex, from: unmappedGeoIdentity)

        let allDispatched = await TestHelpers.waitUntil(
            { dispatched.withLock { $0.count == 8 } && confirmed.withLock { $0 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(allDispatched)

        let records = dispatched.withLock { $0 }
        let expectedUnmapped = TorURLSession.IsolationContext.nostrGeo("dm-\(unmappedGeoIdentity.publicKeyHex.lowercased().prefix(12))")
        var contextsByMessageID: [String: TorURLSession.IsolationContext] = [:]
        for record in records {
            let decoded = try decodeEmbeddedPayload(from: record.event, recipient: recipient)
            switch decoded.payload.type {
            case .delivered, .readReceipt:
                let mid = try #require(String(data: decoded.payload.data, encoding: .utf8))
                contextsByMessageID[mid] = record.context
            case .privateMessage:
                let pm = try decodePrivateMessage(from: decoded.payload)
                contextsByMessageID[pm.messageID] = record.context
            default:
                Issue.record("Unexpected payload type \(decoded.payload.type)")
            }
        }

        #expect(contextsByMessageID["acct-del-1"] == .nostrDM)
        #expect(contextsByMessageID["acct-read-1"] == .nostrDM)
        #expect(contextsByMessageID["geo-del-1"] == .nostrGeo("9q8yy"))
        #expect(contextsByMessageID["geo-read-1"] == .nostrGeo("9q8yy"))
        #expect(contextsByMessageID["geo-pm-1"] == .nostrGeo("9q8yy"))
        #expect(contextsByMessageID["geo-pm-2"] == .nostrGeo("9q8yy"))
        #expect(contextsByMessageID["unmapped-del-1"] == expectedUnmapped)
        #expect(contextsByMessageID["unmapped-read-1"] == expectedUnmapped)
        withExtendedLifetime(transport) {}
    }

    @Test("geohashIsolationContext fails closed when currentIdentity is nil, throws, changes, or geohash-mapped")
    @MainActor
    func geohashIsolationContextFailsClosedAcrossMissingRotatedAndMappedIdentities() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let firstAccount = try NostrIdentity.generate()
        let rotatedAccount = try NostrIdentity.generate()
        let mappedGeo = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()

        enum IdentityBehavior {
            case present(NostrIdentity)
            case missing
            case throwError
        }
        struct TestKeychainError: Error {}

        var behavior: IdentityBehavior = .missing
        let dispatched = OSAllocatedUnfairLock(initialState: [(id: String, context: TorURLSession.IsolationContext)]())
        let probe = NostrTransportProbe()
        let pacer = NostrTransport.AckPacer { delay, action in
            probe.enqueueScheduledAction(delay: delay, action: action)
        }

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: {
                    switch behavior {
                    case .present(let id):
                        return id
                    case .missing:
                        return nil
                    case .throwError:
                        throw TestKeychainError()
                    }
                },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                ackPacer: pacer,
                peerInteropStore: NostrPeerInteropStore(),
                sendEventIsolated: { event, ctx in
                    if let decoded = try? decodeEmbeddedPayload(from: event, recipient: recipient),
                       let mid = String(data: decoded.payload.data, encoding: .utf8) {
                        dispatched.withLock { $0.append((mid, ctx)) }
                    }
                },
                geohashForIdentity: { id in
                    id.publicKeyHex.lowercased() == mappedGeo.publicKeyHex.lowercased() ? "u4pru" : nil
                }
            )
        )

        // 1. currentIdentity == nil -> must NOT match or route onto .nostrDM.
        transport.sendDeliveryAckGeohash(for: "nil-id", toRecipientHex: recipient.publicKeyHex, from: firstAccount)
        let sentNil = await TestHelpers.waitUntil(
            { dispatched.withLock { $0.count == 1 } && probe.scheduledActionCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentNil)
        #expect(dispatched.withLock { $0.last?.context } == .nostrGeo("dm-\(firstAccount.publicKeyHex.lowercased().prefix(12))"))

        // 2. currentIdentity throws -> must NOT route onto .nostrDM.
        behavior = .throwError
        try #require(probe.runNextScheduledAction())
        transport.sendReadReceiptGeohash("throw-id", toRecipientHex: recipient.publicKeyHex, from: firstAccount)
        let sentThrow = await TestHelpers.waitUntil(
            { dispatched.withLock { $0.count == 2 } && probe.scheduledActionCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentThrow)
        #expect(dispatched.withLock { $0.last?.context } == .nostrGeo("dm-\(firstAccount.publicKeyHex.lowercased().prefix(12))"))

        // 3. Explicit geohash mapping wins over currentIdentity equality (fail-closed geohash isolation).
        behavior = .present(mappedGeo)
        try #require(probe.runNextScheduledAction())
        transport.sendDeliveryAckGeohash(for: "mapped-wins", toRecipientHex: recipient.publicKeyHex, from: mappedGeo)
        let sentMapped = await TestHelpers.waitUntil(
            { dispatched.withLock { $0.count == 3 } && probe.scheduledActionCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentMapped)
        #expect(dispatched.withLock { $0.last?.context } == .nostrGeo("u4pru"))

        // 4. Identity rotates before a queued ACK dispatches -> pre-rotation ACK isolates away from the new account's .nostrDM.
        behavior = .present(firstAccount)
        try #require(probe.runNextScheduledAction())
        transport.sendDeliveryAckGeohash(for: "pre-rotate-queued", toRecipientHex: recipient.publicKeyHex, from: firstAccount)
        transport.sendDeliveryAckGeohash(for: "post-queue-before-rotate", toRecipientHex: recipient.publicKeyHex, from: firstAccount)
        let sentFourth = await TestHelpers.waitUntil(
            { dispatched.withLock { $0.count == 4 } && probe.scheduledActionCount == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentFourth)
        behavior = .present(rotatedAccount)
        try #require(probe.runNextScheduledAction())
        let sentFifth = await TestHelpers.waitUntil(
            { dispatched.withLock { $0.count == 5 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(sentFifth)
        let records = dispatched.withLock { $0 }
        #expect(records[3] == ("pre-rotate-queued", .nostrDM))
        #expect(records[4].0 == "post-queue-before-rotate")
        #expect(records[4].1 == .nostrGeo("dm-\(firstAccount.publicKeyHex.lowercased().prefix(12))"))
        withExtendedLifetime(transport) {}
    }

    @Test("Account DELIVERED and READ ACKs leave on the gift-wrap pool, never on the socket that reads the inbox")
    @MainActor
    func accountAcksLeaveOnTheGiftWrapPoolAndNeverOnTheInboxSocket() async throws {
        let fixture = try await makeAccountAckFixture()
        let wrapContext = TorURLSession.IsolationContext.nostrDM.giftWrapSend

        fixture.transport.sendDeliveryAckGeohash(
            for: "acct-msg-live-1",
            toRecipientHex: fixture.peerIdentity.publicKeyHex,
            from: fixture.accountIdentity
        )
        fixture.transport.sendReadReceiptGeohash(
            "acct-msg-live-1",
            toRecipientHex: fixture.peerIdentity.publicKeyHex,
            from: fixture.accountIdentity
        )

        // The gift-wrap pool has not finished its handshake (a slow relay):
        // both acks wait for it. Neither falls back to the connected socket
        // that named the account key in the inbox subscription.
        let acksWaiting = await TestHelpers.waitUntil(
            { fixture.relayManager.confirmedSends.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(acksWaiting)
        let dmConn = try #require(fixture.registry.connection(context: .nostrDM, url: fixture.relay))
        let wrapConn = try #require(fixture.registry.connection(context: wrapContext, url: fixture.relay))
        #expect(dmConn.sentSubscriptionIDs() == ["chat-messages"])
        #expect(dmConn.sentEventIDs().isEmpty)
        #expect(wrapConn.sentEventIDs().isEmpty)

        fixture.registry.completeHandshakes(context: wrapContext)
        let acksSent = await TestHelpers.waitUntil(
            { wrapConn.sentEventIDs().count == 2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(acksSent, "DELIVERED and live READ ACKs must transmit once the gift-wrap socket is connected")
        #expect(dmConn.sentEventIDs().isEmpty)
        #expect(wrapConn.sentSubscriptionIDs().isEmpty)
        #expect(fixture.relayManager.debugPendingMessageQueueCount == 0)
        for relay in NostrRelayManager.builtInRelays {
            #expect(fixture.relayManager.debugActivePoolContexts(for: relay) == [.nostrDM, wrapContext])
        }
        #expect(fixture.registry.requestedContexts == [.nostrDM, wrapContext])

        let decodedTypes = try wrapConn.sentEvents().map { event -> (NoisePayloadType, String) in
            let decoded = try decodeEmbeddedPayload(from: event, recipient: fixture.peerIdentity)
            let mid = try #require(String(data: decoded.payload.data, encoding: .utf8))
            #expect(decoded.packet.recipientID == nil)
            #expect(decoded.packet.senderID != fixture.meshPeerID.routingData)
            return (decoded.payload.type, mid)
        }
        #expect(decodedTypes.count == 2)
        #expect(decodedTypes.contains { $0.0 == .delivered && $0.1 == "acct-msg-live-1" })
        #expect(decodedTypes.contains { $0.0 == .readReceipt && $0.1 == "acct-msg-live-1" })
        withExtendedLifetime(fixture.transport) {}
    }

    @Test("ACKs still waiting for the gift-wrap pool when the relays disconnect fail visibly and stay off the inbox socket")
    @MainActor
    func accountAcksFailVisiblyWhenRelaysDisconnectBeforeTheGiftWrapPoolOpens() async throws {
        let fixture = try await makeAccountAckFixture()
        let failedDeliveryAcks = OSAllocatedUnfairLock(initialState: [String]())
        let completedReads = OSAllocatedUnfairLock(initialState: [Bool]())
        fixture.transport.onDeliveryAckSendFailed = { failure in
            if case .geohash(let messageID, _, _) = failure {
                failedDeliveryAcks.withLock { $0.append(messageID) }
            }
        }
        fixture.transport.onReadReceiptCompleted = { _, _, accepted, _ in
            completedReads.withLock { $0.append(accepted) }
        }

        fixture.transport.sendDeliveryAckGeohash(
            for: "acct-msg-wake-1",
            toRecipientHex: fixture.peerIdentity.publicKeyHex,
            from: fixture.accountIdentity
        )
        fixture.transport.sendReadReceiptGeohash(
            "acct-msg-wake-1",
            toRecipientHex: fixture.peerIdentity.publicKeyHex,
            from: fixture.accountIdentity
        )
        let acksWaiting = await TestHelpers.waitUntil(
            { fixture.relayManager.confirmedSends.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(acksWaiting)

        // A short background wake ends before the gift-wrap pool opened.
        fixture.relayManager.disconnect()

        let reported = await TestHelpers.waitUntil(
            { failedDeliveryAcks.withLock { $0 == ["acct-msg-wake-1"] } && completedReads.withLock { $0 == [false] } },
            timeout: TestConstants.settleTimeout
        )
        #expect(reported, "the DELIVERED failure and the unsent READ must reach their retry paths")
        let dmConn = try #require(fixture.registry.connection(context: .nostrDM, url: fixture.relay))
        #expect(dmConn.sentEventIDs().isEmpty)
        withExtendedLifetime(fixture.transport) {}
    }

    private struct AccountAckFixture {
        let registry: AccountDMRelaySessionRegistry
        let relayManager: NostrRelayManager
        let transport: NostrTransport
        let accountIdentity: NostrIdentity
        let peerIdentity: NostrIdentity
        let meshPeerID: PeerID
        let relay: String
    }

    /// A transport wired to a relay manager whose standing `.nostrDM` pool is
    /// connected and carries the account's inbox subscription. Every other
    /// pool stalls its handshake until the test completes it.
    @MainActor
    private func makeAccountAckFixture() async throws -> AccountAckFixture {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let accountIdentity = try NostrIdentity.generate()
        let peerIdentity = try NostrIdentity.generate()
        let meshPeerID = PeerID(str: "0123456789abcdef")

        let registry = AccountDMRelaySessionRegistry()
        let relayManager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { true },
                hasMutualFavorites: { true },
                hasLocationPermission: { false },
                mutualFavoritesPublisher: Just(Set([Data([0x01])])).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.denied).eraseToAnyPublisher(),
                torEnforced: { true },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { registry.session(for: .nostrDM) },
                // Only the timer between two waiting ACKs fires: an ACK waits
                // until the test opens its pool or disconnects the relays.
                scheduleAfter: { delay, action in
                    if delay == TransportConfig.nostrReadAckInterval { action() }
                },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] },
                makeSessionForContext: { context in
                    registry.session(for: context)
                }
            )
        )
        // A stalled handshake stays stalled until the test completes it.
        relayManager.connectPingTimeoutSeconds = 0

        relayManager.connect()
        relayManager.subscribe(
            filter: .giftWrapsFor(pubkey: accountIdentity.publicKeyHex),
            id: "chat-messages",
            isolationContext: .nostrDM,
            handler: { _ in }
        )
        let relay = try #require(NostrRelayManager.builtInRelays.first)
        let standingConnected = await TestHelpers.waitUntil(
            {
                relayManager.isDMRelayConnected
                    && NostrRelayManager.builtInRelays.allSatisfy {
                        registry.connection(context: .nostrDM, url: $0)?.sentSubscriptionIDs() == ["chat-messages"]
                    }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(standingConnected)

        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { accountIdentity },
                registerPendingGiftWrap: { NostrRelayManager.registerPendingGiftWrap(id: $0) },
                sendEvent: { relayManager.sendEvent($0, isolationContext: .nostrDM) },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { ObservationToken.publisher { relayManager.isDMRelayConnected } },
                peerInteropStore: NostrPeerInteropStore(),
                sendEventIsolated: { event, ctx in
                    relayManager.sendEvent(event, isolationContext: ctx)
                },
                sendEventImmediatelyIsolated: { event, ctx, completion in
                    relayManager.sendEventImmediately(event, isolationContext: ctx, completion: completion)
                },
                geohashForIdentity: { id in
                    relayManager.geohash(forDerivedPubkeyHex: id.publicKeyHex)
                }
            )
        )
        transport.senderPeerID = meshPeerID
        return AccountAckFixture(
            registry: registry,
            relayManager: relayManager,
            transport: transport,
            accountIdentity: accountIdentity,
            peerIdentity: peerIdentity,
            meshPeerID: meshPeerID,
            relay: relay
        )
    }

    @Test("sendPrivateMessageConfirmed invokes completion(false, nil) when transport deallocates before execution")
    @MainActor
    func sendPrivateMessageConfirmedCompletesFalseWhenTransportDeallocates() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data((200..<232).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey).toShort()
        let relationship = makeRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Ephemeral"
        )
        let currentIdentityCalled = OSAllocatedUnfairLock(initialState: false)
        let sendCalled = OSAllocatedUnfairLock(initialState: false)
        let results = OSAllocatedUnfairLock(initialState: [(accepted: Bool, npub: String?)]())
        weak var weakTransport: NostrTransport?

        do {
            var transport: NostrTransport? = NostrTransport(
                keychain: keychain,
                idBridge: idBridge,
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [noiseKey: relationship] },
                    favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                    favoriteStatusForPeerID: { $0 == peerID ? relationship : nil },
                    currentIdentity: {
                        currentIdentityCalled.withLock { $0 = true }
                        return sender
                    },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in sendCalled.withLock { $0 = true } },
                    sendEventImmediately: { _, completion in
                        sendCalled.withLock { $0 = true }
                        completion(true)
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )
            weakTransport = transport
            transport?.sendPrivateMessageConfirmed(
                "drop on dealloc",
                to: peerID,
                messageID: "pm-dealloc-1",
                timestamp: nil
            ) { accepted, npub in
                results.withLock { $0.append((accepted, npub)) }
            }
            // Deallocate synchronously before the spawned MainActor Task begins executing.
            transport = nil
        }

        #expect(weakTransport == nil)

        let settled = await TestHelpers.waitUntil(
            { results.withLock { $0.count == 1 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(settled)

        let recorded = results.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded[0].accepted == false)
        #expect(recorded[0].npub == nil)
        #expect(!currentIdentityCalled.withLock { $0 })
        #expect(!sendCalled.withLock { $0 })
    }

    @Test("Confirmed READ and DELIVERED ACKs report relay acceptance, rejection, and policy suppression accurately")
    @MainActor
    func confirmedReadAndDeliveryAcksReportOutcomesAccurately() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let peerKey = Data(repeating: 0x7A, count: 32)
        let peerID = PeerID(hexData: peerKey)
        let geoPeerID = PeerID(nostr_: recipient.publicKeyHex, geohash: "u4pru")
        let interopStore = NostrPeerInteropStore()

        var relayAccepts = false
        var readReceiptsAllowed = true
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in completion(relayAccepts) },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: interopStore,
                readReceiptsAllowed: { readReceiptsAllowed }
            )
        )
        transport.updateAdditionalNostrRoutes([peerID: recipient.publicKeyHex])

        var enqueued: [(String, PeerID?)] = []
        var completed: [(messageID: String, peerID: PeerID?, accepted: Bool, suppressed: Bool)] = []
        var failedDeliveries: [String] = []
        transport.onReadReceiptEnqueued = { messageID, peer in
            enqueued.append((messageID, peer))
        }
        transport.onReadReceiptCompleted = { messageID, peer, accepted, suppressed in
            completed.append((messageID, peer, accepted, suppressed))
        }
        transport.onDeliveryAckSendFailed = { failure in
            switch failure {
            case .direct(let mid, _), .geohash(let mid, _, _):
                failedDeliveries.append(mid)
            }
        }

        // 1. Relay rejects READ and DELIVERED -> failure callbacks fire (not suppressed).
        transport.sendReadReceipt(
            ReadReceipt(originalMessageID: "read-fail-1", readerID: PeerID(str: "0011223344556677"), readerNickname: "Me"),
            to: peerID
        )
        transport.sendReadReceiptGeohash(
            "geo-read-fail-1",
            toRecipientHex: recipient.publicKeyHex,
            from: sender,
            threadPeerID: geoPeerID
        )
        transport.sendDeliveryAck(for: "deliv-fail-1", to: peerID)
        transport.sendDeliveryAckGeohash(for: "geo-deliv-fail-1", toRecipientHex: recipient.publicKeyHex, from: sender)

        let failuresSettled = await TestHelpers.waitUntil({
            completed.count == 2 && failedDeliveries.count == 2
        }, timeout: TestConstants.settleTimeout)
        #expect(failuresSettled)
        #expect(enqueued.map(\.0) == ["read-fail-1", "geo-read-fail-1"])
        #expect(completed.contains { $0.messageID == "read-fail-1" && $0.peerID == peerID && !$0.accepted && !$0.suppressed })
        #expect(completed.contains { $0.messageID == "geo-read-fail-1" && $0.peerID == geoPeerID && !$0.accepted && !$0.suppressed })
        #expect(Set(failedDeliveries) == ["deliv-fail-1", "geo-deliv-fail-1"])

        // 2. Relay accepts -> READ completes accepted=true, DELIVERED emits no failure.
        relayAccepts = true
        transport.sendReadReceipt(
            ReadReceipt(originalMessageID: "read-ok-1", readerID: PeerID(str: "0011223344556677"), readerNickname: "Me"),
            to: peerID
        )
        transport.sendDeliveryAckGeohash(for: "geo-deliv-ok-1", toRecipientHex: recipient.publicKeyHex, from: sender)
        let okSettled = await TestHelpers.waitUntil({ completed.count == 3 }, timeout: TestConstants.settleTimeout)
        #expect(okSettled)
        #expect(completed.last?.messageID == "read-ok-1")
        #expect(completed.last?.accepted == true)
        #expect(completed.last?.suppressed == false)
        #expect(failedDeliveries.count == 2)

        // 3. Plaintext NIP-17 peer or disabled read receipts -> suppressedByPolicy=true (no retry unmark).
        readReceiptsAllowed = false
        transport.sendReadReceiptGeohash(
            "geo-read-suppressed",
            toRecipientHex: recipient.publicKeyHex,
            from: sender,
            threadPeerID: geoPeerID
        )
        let suppressedSettled = await TestHelpers.waitUntil({ completed.count == 4 }, timeout: TestConstants.settleTimeout)
        #expect(suppressedSettled)
        #expect(completed.last?.messageID == "geo-read-suppressed")
        #expect(completed.last?.accepted == false)
        #expect(completed.last?.suppressed == true)

        readReceiptsAllowed = true
        interopStore.recordMode(.standardNIP17Plaintext, forPubkeyHex: recipient.publicKeyHex)
        transport.sendReadReceipt(
            ReadReceipt(originalMessageID: "read-nip17-suppressed", readerID: PeerID(str: "0011223344556677"), readerNickname: "Me"),
            to: peerID
        )
        let nip17Settled = await TestHelpers.waitUntil({ completed.count == 5 }, timeout: TestConstants.settleTimeout)
        #expect(nip17Settled)
        #expect(completed.last?.messageID == "read-nip17-suppressed")
        #expect(completed.last?.accepted == false)
        #expect(completed.last?.suppressed == true)
        withExtendedLifetime(transport) {}
    }

    @Test("Blocking a mutual favorite by Nostr pubkey or Noise fingerprint immediately drops NostrTransport reachability and recipient resolution")
    @MainActor
    func blockNotificationDropsMutualFavoriteReachabilityAndRecipientNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let sender = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(sender)

            let recipient = try NostrIdentity.generate()
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let fullPeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let fingerprint = noiseKey.sha256Fingerprint()

            #expect(FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "MutualAlice"
            ))
            defer {
                FavoritesPersistenceService.shared.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            let storageSuite = "nostr-transport-block-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: storageSuite) ?? .standard
            storage.removePersistentDomain(forName: storageSuite)
            defer { storage.removePersistentDomain(forName: storageSuite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let nostr = try #require(vm.messageRouter.nostrTransport)

            let initiallyReachable = await TestHelpers.waitUntil({
                nostr.isPeerReachable(fullPeerID) && nostr.isPeerReachable(shortPeerID)
            }, timeout: TestConstants.settleTimeout)
            #expect(initiallyReachable)
            #expect(nostr.resolveRecipientNpub(for: fullPeerID) != nil)
            #expect(vm.hasDirectNostrRoute(for: fullPeerID))

            // 1. Nostr-blocking from a feed drops reachability, recipient npub, and hasDirectNostrRoute immediately.
            identityManager.setNostrBlocked(recipient.publicKeyHex, isBlocked: true)
            let droppedOnNostrBlock = await TestHelpers.waitUntil({
                !nostr.isPeerReachable(fullPeerID) && !nostr.isPeerReachable(shortPeerID)
            }, timeout: TestConstants.settleTimeout)
            #expect(droppedOnNostrBlock)
            #expect(nostr.resolveRecipientNpub(for: fullPeerID) == nil)
            #expect(nostr.resolveRecipientNpub(for: shortPeerID) == nil)
            #expect(!vm.hasDirectNostrRoute(for: fullPeerID))

            // Unblocking restores reachability.
            identityManager.setNostrBlocked(recipient.publicKeyHex, isBlocked: false)
            let restoredAfterNostrUnblock = await TestHelpers.waitUntil({
                nostr.isPeerReachable(fullPeerID) && nostr.isPeerReachable(shortPeerID)
            }, timeout: TestConstants.settleTimeout)
            #expect(restoredAfterNostrUnblock)
            #expect(nostr.resolveRecipientNpub(for: fullPeerID) != nil)
            #expect(vm.hasDirectNostrRoute(for: fullPeerID))

            // 2. Also verify learned NostrPeerRouteStore contact loses hasDirectNostrRoute and NostrTransport reachability on Nostr block.
            let routeNoiseKey = TestHelpers.generateRandomData(length: 32)
            let routeFullID = PeerID(hexData: routeNoiseKey)
            let routeShortID = PeerID(publicKey: routeNoiseKey)
            let routePeer = try NostrIdentity.generate()
            #expect(vm.nostrPeerRouteStore.upsert(
                noisePublicKey: routeNoiseKey,
                nostrPubkey: routePeer.publicKeyHex,
                nickname: "LearnedBob"
            ))
            let routeReady = await TestHelpers.waitUntil({
                nostr.isPeerReachable(routeFullID) && vm.hasDirectNostrRoute(for: routeShortID)
            }, timeout: TestConstants.settleTimeout)
            #expect(routeReady)

            identityManager.setNostrBlocked(routePeer.publicKeyHex, isBlocked: true)
            let routeDropped = await TestHelpers.waitUntil({
                !nostr.isPeerReachable(routeFullID)
                    && !nostr.isPeerReachable(routeShortID)
                    && !vm.hasDirectNostrRoute(for: routeFullID)
                    && !vm.hasDirectNostrRoute(for: routeShortID)
            }, timeout: TestConstants.settleTimeout)
            #expect(routeDropped)

            // 3. Fingerprint-blocking the mutual favorite directly on identityManager also drops NostrTransport reachability.
            identityManager.setBlocked(fingerprint, isBlocked: true)
            NotificationCenter.default.post(
                name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil
            )
            let droppedOnFPBlock = await TestHelpers.waitUntil({
                !nostr.isPeerReachable(fullPeerID) && nostr.resolveRecipientNpub(for: fullPeerID) == nil
            }, timeout: TestConstants.settleTimeout)
            #expect(droppedOnFPBlock)

            // 4. Multi-key contact (mutual favorite stores npub A, signed route exchange stores npub B,
            // and shared group binding stores npub C for the same Noise key): blocking npub A terminally
            // rejects recipient resolution and strips supplemental routes B and C (never falling back to B/C),
            // and blocking npub B also suppresses Nostr reachability for the favorite.
            identityManager.setBlocked(fingerprint, isBlocked: false)
            NotificationCenter.default.post(
                name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil
            )

            let signingKey = TestHelpers.generateRandomData(length: 32)
            let alternateRouteB = try NostrIdentity.generate()
            let groupRouteC = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: fingerprint,
                noisePublicKey: noiseKey,
                signingPublicKey: signingKey,
                claimedNickname: "MutualAlice"
            )
            #expect(vm.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: alternateRouteB.publicKeyHex,
                nickname: "MutualAlice"
            ))
            let myFP = vm.myNoiseFingerprint()
            let groupID = Data(repeating: 0x4E, count: 16)
            let group = BitchatGroup(
                groupID: groupID,
                name: "MultiKeyGroup",
                epoch: 1,
                members: [
                    GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me"),
                    GroupMember(fingerprint: fingerprint, signingKey: signingKey, nickname: "MutualAlice")
                ],
                creatorFingerprint: myFP
            )
            #expect(vm.groupStore.upsert(group, key: Data(repeating: 0xAA, count: BitchatGroup.keyLength)))
            #expect(vm.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: groupID,
                memberFingerprint: fingerprint,
                signingKey: signingKey,
                nostrPubkeyHex: groupRouteC.publicKeyHex
            ))

            let multiKeyReady = await TestHelpers.waitUntil({
                nostr.isPeerReachable(fullPeerID)
                    && vm.computedDirectNostrRoutes()[fullPeerID] == alternateRouteB.publicKeyHex.lowercased()
            }, timeout: TestConstants.settleTimeout)
            #expect(multiKeyReady)

            // Blocking favorite npub A must reject terminally without rerouting to supplemental B or C.
            identityManager.setNostrBlocked(recipient.publicKeyHex, isBlocked: true)
            let rejectedOnBlockedFavorite = await TestHelpers.waitUntil({
                !nostr.isPeerReachable(fullPeerID)
                    && !nostr.isPeerReachable(shortPeerID)
                    && vm.computedDirectNostrRoutes()[fullPeerID] == nil
                    && vm.computedDirectNostrRoutes()[shortPeerID] == nil
            }, timeout: TestConstants.settleTimeout)
            #expect(rejectedOnBlockedFavorite)
            #expect(nostr.resolveRecipientNpub(for: fullPeerID) == nil)
            #expect(nostr.resolveRecipientNpub(for: shortPeerID) == nil)
            #expect(!nostr.canSendFavoriteNotification(to: fullPeerID))
            #expect(!vm.hasDirectNostrRoute(for: fullPeerID))
            #expect(!vm.hasDirectNostrRoute(for: shortPeerID))

            // Unblocking A restores reachability; blocking supplemental B also suppresses the contact.
            identityManager.setNostrBlocked(recipient.publicKeyHex, isBlocked: false)
            let restoredMultiKey = await TestHelpers.waitUntil({
                nostr.isPeerReachable(fullPeerID) && nostr.resolveRecipientNpub(for: fullPeerID) == recipient.npub
            }, timeout: TestConstants.settleTimeout)
            #expect(restoredMultiKey)

            identityManager.setNostrBlocked(alternateRouteB.publicKeyHex, isBlocked: true)
            let rejectedOnBlockedSupplemental = await TestHelpers.waitUntil({
                !nostr.isPeerReachable(fullPeerID)
                    && !nostr.isPeerReachable(shortPeerID)
                    && nostr.resolveRecipientNpub(for: fullPeerID) == nil
                    && nostr.resolveRecipientNpub(for: shortPeerID) == nil
                    && !vm.hasDirectNostrRoute(for: fullPeerID)
            }, timeout: TestConstants.settleTimeout)
            #expect(rejectedOnBlockedSupplemental)
        }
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

private final class AccountDMRelaySessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [TorURLSession.IsolationContext: AccountDMRelayMockSession] = [:]
    private var order: [TorURLSession.IsolationContext] = []

    var requestedContexts: [TorURLSession.IsolationContext] {
        lock.withLock { order }
    }

    func session(for context: TorURLSession.IsolationContext) -> AccountDMRelayMockSession {
        lock.withLock {
            if let existing = sessions[context] {
                return existing
            }
            order.append(context)
            let created = AccountDMRelayMockSession(completePingImmediately: context == .nostrDM)
            sessions[context] = created
            return created
        }
    }

    func connection(context: TorURLSession.IsolationContext, url: String) -> AccountDMRelayMockConnection? {
        lock.withLock {
            sessions[context]?.latestConnection(for: url)
        }
    }

    /// Lets every connection of `context` finish its stalled handshake.
    func completeHandshakes(context: TorURLSession.IsolationContext) {
        let stalled = lock.withLock { sessions[context]?.allConnections() ?? [] }
        stalled.forEach { $0.completeHandshake() }
    }
}

private final class AccountDMRelayMockSession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let completePingImmediately: Bool
    private var connectionsByURL: [String: [AccountDMRelayMockConnection]] = [:]

    init(completePingImmediately: Bool) {
        self.completePingImmediately = completePingImmediately
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let conn = AccountDMRelayMockConnection(completePingImmediately: completePingImmediately)
            connectionsByURL[url.absoluteString, default: []].append(conn)
            return conn
        }
    }

    func latestConnection(for url: String) -> AccountDMRelayMockConnection? {
        lock.withLock { connectionsByURL[url]?.last }
    }

    func allConnections() -> [AccountDMRelayMockConnection] {
        lock.withLock { connectionsByURL.values.flatMap { $0 } }
    }
}

private final class AccountDMRelayMockConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let completePingImmediately: Bool
    private var sentStrings: [String] = []
    private var stalledPong: (@Sendable (Error?) -> Void)?

    init(completePingImmediately: Bool) {
        self.completePingImmediately = completePingImmediately
    }

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        _ = closeCode
        _ = reason
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            lock.withLock { sentStrings.append(text) }
        }
        completionHandler(nil)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        _ = completionHandler
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        if completePingImmediately {
            pongReceiveHandler(nil)
        } else {
            lock.withLock { stalledPong = pongReceiveHandler }
        }
    }

    /// Answers the opening ping that a stalled connection held back.
    func completeHandshake() {
        let pong = lock.withLock { () -> (@Sendable (Error?) -> Void)? in
            defer { stalledPong = nil }
            return stalledPong
        }
        pong?(nil)
    }

    func sentEvents() -> [NostrEvent] {
        let snapshot = lock.withLock { sentStrings }
        return snapshot.compactMap { raw -> NostrEvent? in
            guard let data = raw.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  arr.count >= 2,
                  (arr[0] as? String) == "EVENT",
                  let dict = arr[1] as? [String: Any],
                  let event = try? NostrEvent(from: dict) else {
                return nil
            }
            return event
        }
    }

    func sentSubscriptionIDs() -> [String] {
        let snapshot = lock.withLock { sentStrings }
        return snapshot.compactMap { raw -> String? in
            guard let data = raw.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  arr.count >= 2,
                  (arr[0] as? String) == "REQ" else {
                return nil
            }
            return arr[1] as? String
        }
    }

    func sentEventIDs() -> [String] {
        sentEvents().map(\.id)
    }
}
