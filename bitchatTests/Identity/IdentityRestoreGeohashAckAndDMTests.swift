//
// IdentityRestoreGeohashAckAndDMTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import os
import Testing
@testable import bitchat

@Suite("Identity Restore Geohash ACK & DM Fencing Tests", .serialized)
@MainActor
struct IdentityRestoreGeohashAckAndDMTests {

    private func makeTransport(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:],
        relayConnected: AnyPublisher<Bool, Never> = Just(true).eraseToAnyPublisher(),
        ackPacer: NostrTransport.AckPacer = NostrTransport.sharedAckPacer,
        onSend: @escaping @MainActor @Sendable (NostrEvent) -> Void
    ) -> NostrTransport {
        NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { peerID in
                    favorites.values.first { PeerID(hexData: $0.peerNoisePublicKey).toShort() == peerID }
                },
                currentIdentity: { try idBridge.getCurrentNostrIdentity() },
                registerPendingGiftWrap: { _ in },
                sendEvent: onSend,
                sendEventImmediately: { event, completion in
                    onSend(event)
                    completion(true)
                },
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                relayConnectivity: { relayConnected },
                ackPacer: ackPacer
            )
        )
    }

    private func decodeBase64URL(_ encoded: String) -> Data? {
        var padded = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = padded.count % 4
        if remainder != 0 {
            padded.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: padded)
    }

    private func decodeSenderAndMessageID(
        from giftWrap: NostrEvent,
        recipient: NostrIdentity
    ) throws -> (senderPubkeyHex: String, type: NoisePayloadType, messageID: String) {
        let decrypted = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: giftWrap,
            recipientIdentity: recipient
        )
        guard decrypted.content.hasPrefix("bitchat1:"),
              let packetData = decodeBase64URL(String(decrypted.content.dropFirst("bitchat1:".count))),
              let packet = BitchatPacket.from(packetData),
              let payload = NoisePayload.decode(packet.payload) else {
            throw NSError(domain: "IdentityRestoreGeohashAckAndDMTests", code: 1)
        }
        let messageID: String
        switch payload.type {
        case .delivered, .readReceipt:
            messageID = try #require(String(data: payload.data, encoding: .utf8))
        case .privateMessage:
            let pm = try #require(PrivateMessagePacket.decode(from: payload.data))
            messageID = pm.messageID
        default:
            throw NSError(domain: "IdentityRestoreGeohashAckAndDMTests", code: 2)
        }
        return (decrypted.senderPubkey.lowercased(), payload.type, messageID)
    }

    @Test("Device-seed rotation drops and fences derived geohash ACKs while preserving account direct and inbound account-DM ACKs")
    func seedRotationDropsDerivedGeohashAcksWhilePreservingAccountAcks() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let remotePeer = try NostrIdentity.generate()
            let seedA = Data(repeating: 0xA1, count: 32)
            let seedB = Data(repeating: 0xB2, count: 32)
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)

            let peerNoiseKey = Data((0..<32).map { UInt8($0 + 1) })
            let favoritePeerID = PeerID(hexData: peerNoiseKey).toShort()
            let favorite = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: peerNoiseKey,
                peerNostrPublicKey: remotePeer.npub,
                peerNickname: "Peer",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(),
                lastUpdated: Date()
            )
            let favorites = [peerNoiseKey: favorite]

            let sentEvents = OSAllocatedUnfairLock(initialState: [NostrEvent]())
            let accountTransport = makeTransport(
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                onSend: { event in sentEvents.withLock { $0.append(event) } }
            )
            let geoTransport = makeTransport(
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                onSend: { event in sentEvents.withLock { $0.append(event) } }
            )

            let conversations = ConversationStore()
            let suite = "geo-ack-fence-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                nostrTransport: accountTransport,
                nostrActivationAllowed: { true },
                panicMediaWipe: {}
            )
            vm.geohashNostrTransportStorage = geoTransport
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let geoIdentityA = try vm.deriveNostrIdentity(forGeohash: "9q8yyk")
            #expect(geoIdentityA.publicKeyHex.lowercased() != accountIdentity.publicKeyHex.lowercased())

            let geoThreadPeer = PeerID(nostr_: remotePeer.publicKeyHex)
            let acctThreadPeer = PeerID(nostr_: String(repeating: "c", count: 64))

            // Enqueue both in-flight (head of lane) and paced-queued (tail of lane) ACKs across:
            // 1) derived geohash persona lane (`geoIdentityA`),
            // 2) inbound account-DM ACK lane (`accountIdentity`),
            // 3) direct favorite lane (`AckPacer.directLane`).
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "geo-deliv-1",
                senderPubKey: remotePeer.publicKeyHex,
                from: geoIdentityA
            )
            vm.privateConversationCoordinator.sendReadReceiptIfNeeded(
                to: "geo-read-2",
                senderPubKey: remotePeer.publicKeyHex,
                from: geoIdentityA,
                in: geoThreadPeer
            )
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "acct-inbound-deliv-1",
                senderPubKey: remotePeer.publicKeyHex,
                from: accountIdentity
            )
            vm.privateConversationCoordinator.sendReadReceiptIfNeeded(
                to: "acct-inbound-read-2",
                senderPubKey: remotePeer.publicKeyHex,
                from: accountIdentity,
                in: acctThreadPeer
            )
            accountTransport.sendDeliveryAck(for: "acct-direct-deliv-1", to: favoritePeerID)
            accountTransport.sendReadReceipt(
                ReadReceipt(originalMessageID: "acct-direct-read-2", readerID: vm.meshService.myPeerID, readerNickname: "me"),
                to: favoritePeerID
            )

            let pacerGenBefore = NostrTransport.sharedAckPacer.currentGeneration()

            // Rotate ONLY the device seed (`seedA -> seedB`) under the same primary account identity
            // synchronously before yielding @MainActor.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            #expect(NostrTransport.sharedAckPacer.currentGeneration() == pacerGenBefore)
            #expect(!vm.hasSentGeoDeliveryAck("geo-deliv-1", fromIdentity: geoIdentityA.publicKeyHex))
            #expect(vm.hasSentGeoDeliveryAck("acct-inbound-deliv-1", fromIdentity: accountIdentity.publicKeyHex))

            // Wait for all 4 account ACKs (2 inbound account-DM + 2 direct favorite) to drain across pacing intervals.
            let accountAcksDrained = await TestHelpers.waitUntil(
                { sentEvents.withLock { $0.count >= 4 } },
                timeout: TestConstants.longTimeout
            )
            #expect(accountAcksDrained)
            try? await Task.sleep(nanoseconds: 450_000_000)

            let events = sentEvents.withLock { $0 }
            let decoded = try events.map { try decodeSenderAndMessageID(from: $0, recipient: remotePeer) }
            let sentIDs = Set(decoded.map(\.messageID))
            let senderHexes = Set(decoded.map(\.senderPubkeyHex))

            #expect(sentIDs == [
                "acct-inbound-deliv-1",
                "acct-inbound-read-2",
                "acct-direct-deliv-1",
                "acct-direct-read-2"
            ])
            #expect(senderHexes == [accountIdentity.publicKeyHex.lowercased()])
            #expect(!senderHexes.contains(geoIdentityA.publicKeyHex.lowercased()))

            // Also verify `seedB -> nil` clearing drops queued geohash ACKs from `seedB`.
            sentEvents.withLock { $0.removeAll() }
            let geoIdentityB = try vm.deriveNostrIdentity(forGeohash: "9q8yyk")
            #expect(geoIdentityB.publicKeyHex.lowercased() != geoIdentityA.publicKeyHex.lowercased())

            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "geo-b-deliv-1",
                senderPubKey: remotePeer.publicKeyHex,
                from: geoIdentityB
            )
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "geo-b-deliv-2",
                senderPubKey: remotePeer.publicKeyHex,
                from: geoIdentityB
            )
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: nil)
            model.reloadIdentityAfterRestore(previousNostrIdentity: nil)

            try? await Task.sleep(nanoseconds: 450_000_000)
            #expect(sentEvents.withLock { $0.isEmpty })
            #expect(!vm.hasSentGeoDeliveryAck("geo-b-deliv-1", fromIdentity: geoIdentityB.publicKeyHex))
        }
    }

    @Test("Device-seed rotation fences in-flight geohash DM gift-wraps while post-rotation geohash DMs sign with the new seed")
    func seedRotationFencesInFlightGeohashDirectMessages() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x31, count: 32)
            let seedB = Data(repeating: 0x42, count: 32)
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)

            let sentEvents = OSAllocatedUnfairLock(initialState: [NostrEvent]())
            let geoTransport = makeTransport(
                keychain: keychain,
                idBridge: idBridge,
                onSend: { event in sentEvents.withLock { $0.append(event) } }
            )

            let conversations = ConversationStore()
            let suite = "geo-dm-fence-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                nostrActivationAllowed: { true },
                panicMediaWipe: {}
            )
            vm.geohashNostrTransportStorage = geoTransport
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let geoIdentityA = try vm.deriveNostrIdentity(forGeohash: "u4pru")
            let confirmedOutcome = OSAllocatedUnfairLock<Bool?>(initialState: nil)

            geoTransport.sendPrivateMessageGeohash(
                content: "unconfirmed-pre-rotate",
                toRecipientHex: recipient.publicKeyHex,
                from: geoIdentityA,
                messageID: "geo-unconfirmed-a"
            )
            geoTransport.sendPrivateMessageGeohashConfirmed(
                content: "confirmed-pre-rotate",
                toRecipientHex: recipient.publicKeyHex,
                from: geoIdentityA,
                messageID: "geo-confirmed-a"
            ) { accepted in
                confirmedOutcome.withLock { $0 = accepted }
            }

            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            let settled = await TestHelpers.waitUntil(
                { confirmedOutcome.withLock { $0 != nil } },
                timeout: TestConstants.longTimeout
            )
            #expect(settled)
            #expect(confirmedOutcome.withLock { $0 } == false)
            try? await Task.sleep(nanoseconds: 150_000_000)
            #expect(sentEvents.withLock { $0.isEmpty })

            // Post-reload geohash DM under `seedB` succeeds and signs with `geoIdentityB`.
            let geoIdentityB = try vm.deriveNostrIdentity(forGeohash: "u4pru")
            #expect(geoIdentityB.publicKeyHex.lowercased() != geoIdentityA.publicKeyHex.lowercased())
            let postRotateConfirmed = OSAllocatedUnfairLock<Bool?>(initialState: nil)
            geoTransport.sendPrivateMessageGeohashConfirmed(
                content: "confirmed-post-rotate",
                toRecipientHex: recipient.publicKeyHex,
                from: geoIdentityB,
                messageID: "geo-confirmed-b"
            ) { accepted in
                postRotateConfirmed.withLock { $0 = accepted }
            }

            let postSettled = await TestHelpers.waitUntil(
                { postRotateConfirmed.withLock { $0 == true } && sentEvents.withLock { $0.count == 1 } },
                timeout: TestConstants.longTimeout
            )
            #expect(postSettled)
            let onlyEvent = try #require(sentEvents.withLock { $0.first })
            let decoded = try decodeSenderAndMessageID(from: onlyEvent, recipient: recipient)
            #expect(decoded.senderPubkeyHex == geoIdentityB.publicKeyHex.lowercased())
            #expect(decoded.messageID == "geo-confirmed-b")
        }
    }

    @Test("Queued offline geohash DMs survive same-seed and locked reloads but fail closed on device-seed rotation")
    func queuedGeohashDMsPreserveOnSameSeedAndLockedReloadButFailOnSeedRotation() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x55, count: 32)
            let seedB = Data(repeating: 0x66, count: 32)
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)

            let relayConnected = CurrentValueSubject<Bool, Never>(false)
            let sentEvents = OSAllocatedUnfairLock(initialState: [NostrEvent]())
            let accountTransport = makeTransport(
                keychain: keychain,
                idBridge: idBridge,
                relayConnected: relayConnected.eraseToAnyPublisher(),
                onSend: { event in sentEvents.withLock { $0.append(event) } }
            )
            let geoTransport = makeTransport(
                keychain: keychain,
                idBridge: idBridge,
                relayConnected: relayConnected.eraseToAnyPublisher(),
                onSend: { event in sentEvents.withLock { $0.append(event) } }
            )

            let conversations = ConversationStore()
            let suite = "geo-dm-queue-seed-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                nostrTransport: accountTransport,
                nostrActivationAllowed: { true },
                panicMediaWipe: {}
            )
            vm.geohashNostrTransportStorage = geoTransport
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let geoIdentityA = try vm.deriveNostrIdentity(forGeohash: "9q8yyk")
            let geoPeer = PeerID(nostr_: recipient.publicKeyHex)
            vm.registerNostrKeyMapping(recipient.publicKeyHex, for: geoPeer)
            vm.registerGeoDMGeohash("9q8yyk", for: geoPeer)

            // Queue an outgoing GeoDM while relays are offline.
            vm.privateConversationCoordinator.sendPrivateMessage("queued-under-seed-a", to: geoPeer)
            let queuedMsg = try #require(conversations.conversationsByID[.directPeer(geoPeer)]?.messages.last)
            #expect(queuedMsg.deliveryStatus == .sending)

            // Also record inbound messages on both `geoIdentityA` and `accountIdentity`.
            let inboundGeoPM = try #require(
                PrivateMessagePacket(messageID: "inbound-geo-1", content: "hi geo").encode()
            )
            let inboundAcctPM = try #require(
                PrivateMessagePacket(messageID: "inbound-acct-1", content: "hi acct").encode()
            )
            let acctPeer = PeerID(str: "0123456789abcdef")
            vm.privateConversationCoordinator.handlePrivateMessage(
                NoisePayload(type: .privateMessage, data: inboundGeoPM),
                senderPubkey: recipient.publicKeyHex,
                convKey: geoPeer,
                id: geoIdentityA,
                messageTimestamp: Date(),
                isGeohashDM: true
            )
            vm.privateConversationCoordinator.handlePrivateMessage(
                NoisePayload(type: .privateMessage, data: inboundAcctPM),
                senderPubkey: recipient.publicKeyHex,
                convKey: acctPeer,
                id: accountIdentity,
                messageTimestamp: Date(),
                isGeohashDM: false
            )
            #expect(vm.hasSentGeoDeliveryAck("inbound-geo-1", fromIdentity: geoIdentityA.publicKeyHex))
            #expect(vm.hasSentGeoDeliveryAck("inbound-acct-1", fromIdentity: accountIdentity.publicKeyHex))

            // 1. Same-seed re-import (`seedA -> seedA`) preserves queued GeoDM and markers.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)
            let afterSameSeed = try #require(
                conversations.conversationsByID[.directPeer(geoPeer)]?.messages.first { $0.id == queuedMsg.id }
            )
            #expect(afterSameSeed.deliveryStatus == .sending)
            #expect(vm.hasSentGeoDeliveryAck("inbound-geo-1", fromIdentity: geoIdentityA.publicKeyHex))

            // 2. Transient `.deviceLocked` during reload preserves queued GeoDM and markers.
            idBridge.clearInMemoryCaches()
            keychain.simulatedGenericReadError = .deviceLocked
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)
            keychain.simulatedGenericReadError = nil
            let afterLocked = try #require(
                conversations.conversationsByID[.directPeer(geoPeer)]?.messages.first { $0.id == queuedMsg.id }
            )
            #expect(afterLocked.deliveryStatus == .sending)
            #expect(vm.hasSentGeoDeliveryAck("inbound-geo-1", fromIdentity: geoIdentityA.publicKeyHex))

            // Drain any initial ACKs before rotating seed so we measure post-rotation sends cleanly.
            NostrTransport.sharedAckPacer.resetForPanic()
            sentEvents.withLock { $0.removeAll() }

            // 3. Rotating `seedA -> seedB` marks the queued GeoDM failed and never flushes it under `seedB`.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            let afterRotate = try #require(
                conversations.conversationsByID[.directPeer(geoPeer)]?.messages.first { $0.id == queuedMsg.id }
            )
            if case .failed = afterRotate.deliveryStatus {
                // Expected: retired geohash persona's unsent DM fails closed rather than sending from seedB.
            } else {
                Issue.record("Expected queued GeoDM to fail on seed rotation, got \(String(describing: afterRotate.deliveryStatus))")
            }
            #expect(!vm.hasSentGeoDeliveryAck("inbound-geo-1", fromIdentity: geoIdentityA.publicKeyHex))
            #expect(vm.hasSentGeoDeliveryAck("inbound-acct-1", fromIdentity: accountIdentity.publicKeyHex))

            relayConnected.send(true)
            await Task.yield()
            vm.privateConversationCoordinator.flushPendingGeohashDMs()
            try? await Task.sleep(nanoseconds: 150_000_000)
            #expect(sentEvents.withLock { $0.isEmpty })

            // Replaying the inbound account DM is still deduplicated by `seenInboundGeoDMs`.
            let acctCountBeforeReplay = conversations.conversationsByID[.directPeer(acctPeer)]?.messages.count ?? 0
            vm.privateConversationCoordinator.handlePrivateMessage(
                NoisePayload(type: .privateMessage, data: inboundAcctPM),
                senderPubkey: recipient.publicKeyHex,
                convKey: acctPeer,
                id: accountIdentity,
                messageTimestamp: Date(),
                isGeohashDM: false
            )
            #expect(conversations.conversationsByID[.directPeer(acctPeer)]?.messages.count == acctCountBeforeReplay)
        }
    }

    @Test("Lazy direct NostrIdentityBridge seed creation before restore still fences retired geohash ACKs on seed import")
    func directBridgeLazySeedCreationBeforeRestoreStillFencesRetiredGeohashAcks() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            // Import account identity with NO device seed yet before ChatViewModel initializes.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: nil)

            let sentEvents = OSAllocatedUnfairLock(initialState: [NostrEvent]())
            let geoTransport = makeTransport(
                keychain: keychain,
                idBridge: idBridge,
                onSend: { event in sentEvents.withLock { $0.append(event) } }
            )

            let conversations = ConversationStore()
            let suite = "geo-lazy-seed-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                nostrActivationAllowed: { true },
                panicMediaWipe: {}
            )
            vm.geohashNostrTransportStorage = geoTransport
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            // Materialize a random seed directly on `idBridge` (bypassing `vm.deriveNostrIdentity`).
            let lazyGeoIdentity = try idBridge.deriveIdentity(forGeohash: "u4pru")
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "lazy-geo-deliv-1",
                senderPubKey: recipient.publicKeyHex,
                from: lazyGeoIdentity
            )
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "lazy-geo-deliv-2",
                senderPubKey: recipient.publicKeyHex,
                from: lazyGeoIdentity
            )

            // Import a backup carrying a different explicit device seed under the same account key.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: Data(repeating: 0x77, count: 32))
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            try? await Task.sleep(nanoseconds: 450_000_000)
            #expect(sentEvents.withLock { $0.isEmpty })
            #expect(!vm.hasSentGeoDeliveryAck("lazy-geo-deliv-1", fromIdentity: lazyGeoIdentity.publicKeyHex))
        }
    }
}
