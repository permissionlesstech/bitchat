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
import Tor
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

    /// Relay manager whose `.nostrDM` sockets open at once while every
    /// `.nostrGeo` socket waits for `completeAllPendingPings(for:)`.
    private func makeGeoRotationRelayManager(
        sessionRegistry: GeoRotationRelaySessionRegistry
    ) -> NostrRelayManager {
        NostrRelayManager(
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
                makeSession: { sessionRegistry.session(for: .nostrDM) },
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] },
                makeSessionForContext: { context in
                    sessionRegistry.session(for: context)
                }
            )
        )
    }

    /// `NostrTransport` wired to `relayManager` the way `Dependencies.live`
    /// wires it to `NostrRelayManager.shared`.
    private func makeRelayBackedTransport(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        relayManager: NostrRelayManager,
        geohash: String
    ) -> NostrTransport {
        NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { try idBridge.getCurrentNostrIdentity() },
                registerPendingGiftWrap: { _ in },
                sendEvent: { relayManager.sendEvent($0, isolationContext: .nostrDM) },
                sendEventImmediately: { event, completion in
                    relayManager.sendEventImmediately(event, isolationContext: .nostrDM, completion: completion)
                },
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                relayConnectivity: { ObservationToken.publisher { relayManager.isDMRelayConnected } },
                ackPacer: NostrTransport.sharedAckPacer,
                sendEventIsolated: { event, ctx in
                    relayManager.sendEvent(event, isolationContext: ctx)
                },
                sendEventImmediatelyIsolated: { event, ctx, completion in
                    relayManager.sendEventImmediately(event, isolationContext: ctx, completion: completion)
                },
                cancelDeferredGeohashSends: {
                    relayManager.cancelDeferredGeohashSends()
                },
                geohashForIdentity: { identity in
                    let hex = identity.publicKeyHex.lowercased()
                    if (try? idBridge.deriveIdentity(forGeohash: geohash))?.publicKeyHex.lowercased() == hex {
                        return geohash
                    }
                    return relayManager.geohash(forDerivedPubkeyHex: hex)
                }
            )
        )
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
            // A receipt is marked as sent only while a relay is connected.
            relayConnected.send(true)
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

            // Offline again: this geohash receipt waits, and must not go out after the seed rotation.
            relayConnected.send(false)
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "inbound-geo-offline",
                senderPubKey: recipient.publicKeyHex,
                from: geoIdentityA
            )
            #expect(!vm.hasSentGeoDeliveryAck("inbound-geo-offline", fromIdentity: geoIdentityA.publicKeyHex))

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

    @Test("Panic wipe clears device-seed rotation snapshots on ChatViewModel and NostrIdentityBridge and never retains raw seed bytes")
    func panicWipeClearsDeviceSeedSnapshotsAndNeverRetainsRawSeedMaterial() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let seedA = Data((0..<32).map { UInt8(0x50 + $0) })
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)

            let conversations = ConversationStore()
            let suite = "geo-panic-seed-wipe-\(UUID().uuidString)"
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
                panicMediaWipe: {}
            )

            _ = try vm.deriveNostrIdentity(forGeohash: "9q8yyk")
            let expectedDigest = NostrIdentityBridge.deviceSeedFingerprint(for: seedA)
            #expect(expectedDigest != seedA)
            #expect(vm.lastObservedDeviceSeedState == .present(expectedDigest))
            #expect(idBridge.lastMaterializedDeviceSeedFingerprintSnapshot() == expectedDigest)

            #expect(vm.panicClearAllData(restartServices: false))

            #expect(vm.lastObservedDeviceSeedState == .absent)
            #expect(idBridge.lastMaterializedDeviceSeedFingerprintSnapshot() == nil)
            #expect(idBridge.persistedDeviceSeedState() == .absent)
            #expect(idBridge.exportDeviceSeedIfPresent() == nil)
        }
    }

    @Test("Device-seed rotation cancels relay-held awaiting-connect GeoDM wraps before socket connect while reconciling already-published relay OKs")
    func seedRotationCancelsRelayHeldDeferredGeohashWrapsAndReconcilesAlreadyPublishedRelayAcks() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x1A, count: 32)
            let seedB = Data(repeating: 0x2B, count: 32)
            let seedC = Data(repeating: 0x3C, count: 32)
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)

            let relayURL = try #require(NostrRelayManager.builtInRelays.first)
            let sessionRegistry = GeoRotationRelaySessionRegistry()
            let relayManager = makeGeoRotationRelayManager(sessionRegistry: sessionRegistry)
            defer { relayManager.resetForPanicWipe() }

            relayManager.connect()
            let dmConnected = await TestHelpers.waitUntil(
                { relayManager.isDMRelayConnected },
                timeout: TestConstants.settleTimeout
            )
            try #require(dmConnected)

            let accountTransport = makeRelayBackedTransport(
                keychain: keychain,
                idBridge: idBridge,
                relayManager: relayManager,
                geohash: "9q8yyk"
            )
            let geoTransport = makeRelayBackedTransport(
                keychain: keychain,
                idBridge: idBridge,
                relayManager: relayManager,
                geohash: "9q8yyk"
            )

            let conversations = ConversationStore()
            let suite = "geo-deferred-cancel-\(UUID().uuidString)"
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
            vm.nostrRelayManager = relayManager
            vm.geohashNostrTransportStorage = geoTransport
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let geoContext = TorURLSession.IsolationContext.nostrGeo("9q8yyk")
            let geoIdentityA = try vm.deriveNostrIdentity(forGeohash: "9q8yyk")
            relayManager.recordDerivedGeohashIdentity(pubkeyHex: geoIdentityA.publicKeyHex, geohash: "9q8yyk")
            let geoPeer = PeerID(nostr_: recipient.publicKeyHex)
            vm.registerNostrKeyMapping(recipient.publicKeyHex, for: geoPeer)
            vm.registerGeoDMGeohash("9q8yyk", for: geoPeer)

            // Part 1: `.nostrGeo` socket is still opening (`awaitingConnectPools`); wrap is held by relayManager.
            vm.privateConversationCoordinator.sendPrivateMessage("held-while-connecting", to: geoPeer)
            let deferredMsg = try #require(conversations.conversationsByID[.directPeer(geoPeer)]?.messages.last)
            let parkedInConfirmedSends = await TestHelpers.waitUntil(
                {
                    relayManager.confirmedSends.values.contains {
                        !$0.awaitingConnectPools.isEmpty && $0.awaitingPools.isEmpty
                    }
                },
                timeout: TestConstants.settleTimeout
            )
            try #require(parkedInConfirmedSends)
            let connectingGeoSocket = try #require(sessionRegistry.connection(context: geoContext, url: relayURL))
            #expect(connectingGeoSocket.sentEvents().isEmpty)

            // Rotate `seedA -> seedB` before `.nostrGeo` finishes opening.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            #expect(!relayManager.confirmedSends.values.contains {
                $0.awaitingPools.contains(where: { $0.context.isDynamicGeohash })
                    || $0.awaitingConnectPools.contains(where: { $0.context.isDynamicGeohash })
            })
            let deferredAfterRotate = try #require(
                conversations.conversationsByID[.directPeer(geoPeer)]?.messages.first { $0.id == deferredMsg.id }
            )
            if case .failed = deferredAfterRotate.deliveryStatus {
                // Expected: relay-held wrap was cancelled before socket connect.
            } else {
                Issue.record("Expected deferred GeoDM to fail on seed rotation, got \(deferredAfterRotate.deliveryStatus)")
            }

            // Now complete the `.nostrGeo` socket handshake: `flushConfirmedSendsAwaitingConnect` must NOT publish the retired wrap.
            sessionRegistry.setCompletePingImmediately(true, for: geoContext)
            sessionRegistry.completeAllPendingPings(for: geoContext)
            let geoPoolKey = RelayPoolKey(url: relayURL, context: geoContext)
            let geoConnected = await TestHelpers.waitUntil(
                { relayManager.connectedConnection(for: geoPoolKey) != nil },
                timeout: TestConstants.settleTimeout
            )
            try #require(geoConnected)
            #expect(sessionRegistry.allSentEvents(for: geoContext).isEmpty)

            // Part 2: With `.nostrGeo` already connected, send a GeoDM under `seedB` so the EVENT frame is written before rotation.
            let geoIdentityB = try vm.deriveNostrIdentity(forGeohash: "9q8yyk")
            relayManager.recordDerivedGeohashIdentity(pubkeyHex: geoIdentityB.publicKeyHex, geohash: "9q8yyk")
            vm.privateConversationCoordinator.sendPrivateMessage("published-before-rotation", to: geoPeer)
            let publishedMsg = try #require(conversations.conversationsByID[.directPeer(geoPeer)]?.messages.last)
            let writtenToWire = await TestHelpers.waitUntil(
                { !connectingGeoSocket.sentEvents().isEmpty },
                timeout: TestConstants.settleTimeout
            )
            try #require(writtenToWire)
            let wireEvent = try #require(connectingGeoSocket.sentEvents().first)

            // Rotate `seedB -> seedC` while awaiting NIP-01 `OK` for the already-transmitted frame.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedC)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            // Relay confirms `OK` for the already-published event: status reconciles to `.sent` instead of staying `.failed`.
            relayManager.resolveConfirmedSend(eventID: wireEvent.id, poolKey: geoPoolKey, accepted: true)
            let reconciled = await TestHelpers.waitUntil(
                {
                    conversations.conversationsByID[.directPeer(geoPeer)]?.messages
                        .first(where: { $0.id == publishedMsg.id })?.deliveryStatus == .sent
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(reconciled)
        }
    }

    @Test("Device-seed rotation drops own queued geohash wraps but keeps peer events the gateway queued for the same geo relay")
    func seedRotationKeepsGatewayCarriedPeerEventsQueuedForGeoRelay() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let accountIdentity = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x4D, count: 32)
            let seedB = Data(repeating: 0x5E, count: 32)
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedA)

            let geohash = "9q8yyk"
            let relayURL = try #require(NostrRelayManager.builtInRelays.first)
            let geoContext = TorURLSession.IsolationContext.nostrGeo(geohash)
            let geoPoolKey = RelayPoolKey(url: relayURL, context: geoContext)
            let sessionRegistry = GeoRotationRelaySessionRegistry()
            let relayManager = makeGeoRotationRelayManager(sessionRegistry: sessionRegistry)
            defer { relayManager.resetForPanicWipe() }

            relayManager.connect()
            let dmConnected = await TestHelpers.waitUntil(
                { relayManager.isDMRelayConnected },
                timeout: TestConstants.settleTimeout
            )
            try #require(dmConnected)

            let accountTransport = makeRelayBackedTransport(
                keychain: keychain,
                idBridge: idBridge,
                relayManager: relayManager,
                geohash: geohash
            )
            let geoTransport = makeRelayBackedTransport(
                keychain: keychain,
                idBridge: idBridge,
                relayManager: relayManager,
                geohash: geohash
            )

            let conversations = ConversationStore()
            let suite = "geo-gateway-keep-\(UUID().uuidString)"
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
            vm.nostrRelayManager = relayManager
            vm.geohashNostrTransportStorage = geoTransport
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            // (a) Own GeoDM wrap under `seedA`: the `.nostrGeo` socket is still opening, so it waits in `messageQueue`.
            let geoIdentityA = try vm.deriveNostrIdentity(forGeohash: geohash)
            geoTransport.sendPrivateMessageGeohash(
                content: "own-under-seed-a",
                toRecipientHex: recipient.publicKeyHex,
                from: geoIdentityA,
                messageID: "own-geo-dm-a"
            )
            let ownQueued = await TestHelpers.waitUntil(
                {
                    relayManager.messageQueue.contains {
                        $0.event.kind == NostrProtocol.EventKind.giftWrap.rawValue && $0.pendingPools.contains(geoPoolKey)
                    }
                },
                timeout: TestConstants.settleTimeout
            )
            try #require(ownQueued)
            let ownWrapID = try #require(
                relayManager.messageQueue.first { $0.event.kind == NostrProtocol.EventKind.giftWrap.rawValue }?.event.id
            )

            // (b) A mesh peer's event deposited with this device as gateway, published like `publishToGeoRelays`.
            let gatewaySuite = "geo-gateway-keep-gw-\(UUID().uuidString)"
            let gatewayDefaults = try #require(UserDefaults(suiteName: gatewaySuite))
            defer { gatewayDefaults.removePersistentDomain(forName: gatewaySuite) }
            let gateway = GatewayService(defaults: gatewayDefaults)
            gateway.publishToRelays = { event, _ in
                relayManager.sendEvent(event, to: [relayURL])
            }
            gateway.relaysConnected = { relayManager.isConnected }
            gateway.setEnabled(true)
            let peerEvent = try NostrProtocol.createEphemeralGeohashEvent(
                content: "carried for a mesh peer",
                geohash: geohash,
                senderIdentity: try NostrIdentity.generate(),
                nickname: "peer"
            )
            let carrier = try #require(NostrCarrierPacket(direction: .toGateway, geohash: geohash, event: peerEvent))
            gateway.handleMeshCarrier(
                try #require(carrier.encode()),
                from: PeerID(str: "1122334455667788"),
                directedToUs: true
            )
            #expect(relayManager.messageQueue.contains {
                $0.event.id == peerEvent.id && $0.pendingPools.contains(geoPoolKey)
            })

            // Rotate `seedA -> seedB` before the `.nostrGeo` socket opens.
            _ = try idBridge.importNostrIdentity(accountIdentity, deviceSeed: seedB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: accountIdentity)

            #expect(!relayManager.messageQueue.contains { $0.event.id == ownWrapID })
            #expect(relayManager.messageQueue.contains {
                $0.event.id == peerEvent.id && $0.pendingPools.contains(geoPoolKey)
            })

            // The gateway already marked the peer event as published, so only this queue can still deliver it.
            sessionRegistry.setCompletePingImmediately(true, for: geoContext)
            sessionRegistry.completeAllPendingPings(for: geoContext)
            let peerEventPublished = await TestHelpers.waitUntil(
                { sessionRegistry.allSentEvents(for: geoContext).contains { $0.id == peerEvent.id } },
                timeout: TestConstants.settleTimeout
            )
            #expect(peerEventPublished)
            #expect(!sessionRegistry.allSentEvents(for: geoContext).contains { $0.id == ownWrapID })
        }
    }
}

private final class GeoRotationRelaySessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [TorURLSession.IsolationContext: GeoRotationMockRelaySession] = [:]

    func session(for context: TorURLSession.IsolationContext) -> GeoRotationMockRelaySession {
        lock.withLock {
            if let existing = sessions[context] {
                return existing
            }
            let created = GeoRotationMockRelaySession(completePingImmediately: context == .nostrDM)
            sessions[context] = created
            return created
        }
    }

    func setCompletePingImmediately(_ value: Bool, for context: TorURLSession.IsolationContext) {
        session(for: context).setCompletePingImmediately(value)
    }

    func completeAllPendingPings(for context: TorURLSession.IsolationContext) {
        session(for: context).completeAllPendingPings()
    }

    func allSentEvents(for context: TorURLSession.IsolationContext) -> [NostrEvent] {
        session(for: context).allSentEvents()
    }

    func connection(context: TorURLSession.IsolationContext, url: String) -> GeoRotationMockRelayConnection? {
        lock.withLock { sessions[context]?.latestConnection(for: url) }
    }
}

private final class GeoRotationMockRelaySession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var completePingImmediately: Bool
    private var connectionsByURL: [String: [GeoRotationMockRelayConnection]] = [:]

    init(completePingImmediately: Bool) {
        self.completePingImmediately = completePingImmediately
    }

    func setCompletePingImmediately(_ value: Bool) {
        lock.withLock { completePingImmediately = value }
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let conn = GeoRotationMockRelayConnection(completePingImmediately: completePingImmediately)
            connectionsByURL[url.absoluteString, default: []].append(conn)
            return conn
        }
    }

    func latestConnection(for url: String) -> GeoRotationMockRelayConnection? {
        lock.withLock { connectionsByURL[url]?.last }
    }

    func completeAllPendingPings() {
        let conns = lock.withLock { connectionsByURL.values.flatMap { $0 } }
        for conn in conns {
            conn.completePendingPings()
        }
    }

    func allSentEvents() -> [NostrEvent] {
        let conns = lock.withLock { connectionsByURL.values.flatMap { $0 } }
        return conns.flatMap { $0.sentEvents() }
    }
}

private final class GeoRotationMockRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let completePingImmediately: Bool
    private var sentStrings: [String] = []
    private var pendingPongs: [@Sendable (Error?) -> Void] = []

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
            lock.withLock { pendingPongs.append(pongReceiveHandler) }
        }
    }

    func completePendingPings() {
        let handlers = lock.withLock { () -> [@Sendable (Error?) -> Void] in
            let copy = pendingPongs
            pendingPongs.removeAll()
            return copy
        }
        for handler in handlers {
            handler(nil)
        }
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
}
