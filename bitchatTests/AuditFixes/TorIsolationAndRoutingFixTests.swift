//
// TorIsolationAndRoutingFixTests.swift
// bitchatTests
//
// Regression suite covering:
// 1. [M3 — #27-C-H2 / T3] Multi-context Tor stream isolation (`.nostrDM`,
//    bounded-LRU `.nostrGeo(geohash)`, `.nostrCourier`) and separated
//    `NostrRelayManager` WebSocket pools across `NostrTransport`,
//    `GeohashSubscriptionManager`, and `BridgeCourierService`.
// 2. [#27-C-L1] `TorManager` slow cold bootstrap (`>80s`) auto-recovery
//    without stranding a live Rust Arti client, plus clean restartability
//    after an early non-storage exit.
// 3. [#14-L1] `VerificationQR.fromURL` `v == 1` validation, re-scan/timeout/
//    disconnect recovery in `ChatVerificationCoordinator.beginQRVerification`,
//    and `pending.noiseKeyHex` SHA-256 fingerprint assertion in
//    `handleVerifyResponsePayload`.
// 4. [#27-C-M3 / C12] `ChatVouchCoordinator` verification & binding of
//    `VouchAttestation.voucheeSigningKey` (`TLV 0x02`) against TOFU spoofing
//    and rejection of conflicting vouches against authenticated signing keys.
// 5. [#18-L1, #18-L2, #18-L3] `MessageRouter.retrySecurePrivateMessagesAfterAuthentication`
//    `onMessageSent` & connected-failover parity, `retryBridgeCourierDeposits`
//    physical BLE courier handoff on retention expiry, and
//    `BLEService.applyRouteIfAvailable` avoiding 64B signatures on unsigned
//    packets.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Network
import os
import Testing
@testable import Tor
@testable import bitchat

@Suite("Audit Fixes: Tor Stream Isolation, Relay Pools, Verification, Vouch & Routing", .serialized)
struct TorIsolationAndRoutingFixTests {

    // MARK: - 1. [M3 — #27-C-H2 / T3] Multi-Context Tor Stream Isolation & Relay Pools

    @Test("TorURLSession transmits distinct RFC 1929 SOCKS5 usernames for .nostrDM, .nostrGeo, and .nostrCourier")
    func torURLSessionTransmitsDistinctSocks5UsernamesPerIsolationScope() async throws {
        struct CapturedSocksAuth: Equatable, Sendable {
            let username: String
            let password: String
        }

        let captured = OSAllocatedUnfairLock(initialState: [CapturedSocksAuth]())
        let boundPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let serverQueue = DispatchQueue(label: "audit.tor.socks5.server")

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        defer { listener.cancel() }

        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                boundPort.withLock { $0 = port }
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            conn.receive(minimumIncompleteLength: 2, maximumLength: 260) { greeting, _, _, err in
                guard err == nil, let greeting, greeting.count >= 2, greeting[0] == 0x05 else {
                    conn.cancel()
                    return
                }
                let nmethods = Int(greeting[1])
                let finishGreeting: @Sendable (Data) -> Void = { fullGreeting in
                    guard fullGreeting.count >= 2 + nmethods else {
                        conn.cancel()
                        return
                    }
                    // Select RFC 1929 username/password auth (0x02).
                    conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { sendErr in
                        guard sendErr == nil else {
                            conn.cancel()
                            return
                        }
                        conn.receive(minimumIncompleteLength: 3, maximumLength: 520) { authData, _, _, authErr in
                            guard authErr == nil, let authData, authData.count >= 3, authData[0] == 0x01 else {
                                conn.cancel()
                                return
                            }
                            let ulen = Int(authData[1])
                            guard authData.count >= 2 + ulen + 1 else {
                                conn.cancel()
                                return
                            }
                            let uBytes = authData.subdata(in: 2..<(2 + ulen))
                            let plen = Int(authData[2 + ulen])
                            guard authData.count >= 3 + ulen + plen else {
                                conn.cancel()
                                return
                            }
                            let pBytes = authData.subdata(in: (3 + ulen)..<(3 + ulen + plen))
                            let user = String(data: uBytes, encoding: .utf8) ?? ""
                            let pass = String(data: pBytes, encoding: .utf8) ?? ""
                            captured.withLock { $0.append(CapturedSocksAuth(username: user, password: pass)) }
                            // Reply auth success (0x01, 0x00), then refuse CONNECT cleanly so URLSession settles fast.
                            conn.send(content: Data([0x01, 0x00]), completion: .contentProcessed { _ in
                                conn.receive(minimumIncompleteLength: 4, maximumLength: 520) { _, _, _, _ in
                                    conn.send(
                                        content: Data([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0]),
                                        completion: .contentProcessed { _ in conn.cancel() }
                                    )
                                }
                            })
                        }
                    })
                }
                if greeting.count >= 2 + nmethods {
                    finishGreeting(greeting)
                } else {
                    let missing = (2 + nmethods) - greeting.count
                    conn.receive(minimumIncompleteLength: missing, maximumLength: missing) { rest, _, _, _ in
                        finishGreeting(greeting + (rest ?? Data()))
                    }
                }
            }
        }
        listener.start(queue: serverQueue)

        let ready = await TestHelpers.waitUntil(
            { boundPort.withLock { $0 != nil } },
            timeout: TestConstants.settleTimeout
        )
        try #require(ready)
        let port = try #require(boundPort.withLock { $0 })

        let torSession = TorURLSession(socksHost: "127.0.0.1", socksPort: Int(port), maxCachedGeoSessions: 8)
        torSession.setProxyMode(useTor: true)
        let epoch1 = torSession.currentEpochNonce

        let dmURLSession = torSession.session(for: .nostrDM)
        let geoURLSessionA = torSession.session(for: .nostrGeo("9q8yy"))
        let geoURLSessionB = torSession.session(for: .nostrGeo("u4pruyd"))
        let courierURLSession = torSession.session(for: .nostrCourier)

        #expect(dmURLSession !== geoURLSessionA)
        #expect(dmURLSession !== courierURLSession)
        #expect(geoURLSessionA !== geoURLSessionB)
        #expect(geoURLSessionA !== courierURLSession)

        func issueProbe(on session: URLSession, targetCount: Int) async throws {
            var req = URLRequest(url: try #require(URL(string: "https://relay.primal.net/")))
            req.timeoutInterval = 3
            let task = session.dataTask(with: req) { _, _, _ in }
            task.resume()
            let observed = await TestHelpers.waitUntil(
                { captured.withLock { $0.count >= targetCount } },
                timeout: TestConstants.settleTimeout
            )
            task.cancel()
            try #require(observed)
        }

        try await issueProbe(on: dmURLSession, targetCount: 1)
        try await issueProbe(on: geoURLSessionA, targetCount: 2)
        try await issueProbe(on: geoURLSessionB, targetCount: 3)
        try await issueProbe(on: courierURLSession, targetCount: 4)

        let snapshot = captured.withLock { $0 }
        #expect(snapshot.count == 4)
        #expect(snapshot[0] == CapturedSocksAuth(username: "nostr-dm", password: epoch1))
        #expect(snapshot[1] == CapturedSocksAuth(username: "nostr-geo:9q8yy", password: epoch1))
        #expect(snapshot[2] == CapturedSocksAuth(username: "nostr-geo:u4pruyd", password: epoch1))
        #expect(snapshot[3] == CapturedSocksAuth(username: "nostr-courier", password: epoch1))

        // Verify URLSessionWebSocketTask also honors ProxyConfiguration + RFC 1929
        // credentials and sends a fresh rotated password after rotateSession(for:).
        let wsTask1 = dmURLSession.webSocketTask(with: try #require(URL(string: "wss://relay.damus.io")))
        wsTask1.resume()
        let ws1Observed = await TestHelpers.waitUntil(
            { captured.withLock { $0.count >= 5 } },
            timeout: TestConstants.settleTimeout
        )
        wsTask1.cancel(with: .goingAway, reason: nil)
        try #require(ws1Observed)

        torSession.rotateSession(for: .nostrDM)
        let rotatedPassword = torSession.currentPassword(for: .nostrDM)
        #expect(rotatedPassword != epoch1)

        let rotatedDMURLSession = torSession.session(for: .nostrDM)
        let wsTask2 = rotatedDMURLSession.webSocketTask(with: try #require(URL(string: "wss://relay.damus.io")))
        wsTask2.resume()
        let ws2Observed = await TestHelpers.waitUntil(
            { captured.withLock { $0.count >= 6 } },
            timeout: TestConstants.settleTimeout
        )
        wsTask2.cancel(with: .goingAway, reason: nil)
        try #require(ws2Observed)

        let wsSnapshot = captured.withLock { $0 }
        #expect(wsSnapshot[4] == CapturedSocksAuth(username: "nostr-dm", password: epoch1))
        #expect(wsSnapshot[5] == CapturedSocksAuth(username: "nostr-dm", password: rotatedPassword))
    }

    @Test("NostrRelayManager opens distinct WebSocket connections per isolation context on the same relay URL and cleans up geohash pools on channel switch and panic wipe")
    @MainActor
    func nostrRelayManagerSeparatesPoolsOnIdenticalRelayURLAndEvictsDepartedGeohash() async throws {
        let sharedRelay = "wss://relay.primal.net"
        let harness = ContextAwareRelayHarness(customRelays: [])

        // 1. Account DM subscription (`chat-messages`) + DM send on `.nostrDM`.
        let accountIdentity = try NostrIdentity.generate()
        let dmReceived = OSAllocatedUnfairLock(initialState: [String]())
        harness.manager.subscribe(
            filter: .giftWrapsFor(pubkey: accountIdentity.publicKeyHex),
            id: "chat-messages",
            relayUrls: [sharedRelay],
            isolationContext: .nostrDM,
            handler: { event in
                dmReceived.withLock { $0.append(event.id) }
            }
        )

        // 2. Geohash channel + Geohash DM via `GeohashSubscriptionManager` targeting the SAME `wss://relay.primal.net`.
        let geoContext = MinimalGeohashContext(relayManager: harness.manager)
        let geoIdentity = try NostrIdentity.generate()
        geoContext.identitiesByGeohash["9q8yy"] = geoIdentity
        let presence = GeoPresenceTracker(context: geoContext)
        let inbound = NostrInboundPipeline(context: geoContext, presence: presence)
        let subscriptionManager = GeohashSubscriptionManager(
            context: geoContext,
            inbound: inbound,
            presence: presence,
            dependencies: GeohashSubscriptionDependencies(
                defaultRelayManager: { harness.manager },
                closestRelays: { _, _ in [sharedRelay] },
                isTorReady: { true },
                isForeground: { true },
                rebroadcastRelayEvent: { _, _, _ in },
                uplinkViaMesh: { _, _ in false }
            )
        )
        subscriptionManager.switchLocationChannel(
            to: .location(GeohashChannel(level: .city, geohash: "9q8yy"))
        )

        // 3. BridgeCourierService courier drop subscriptions (one context per watched UTC day) + confirmed drop publish on `.nostrCourier` targeting the SAME `wss://relay.primal.net`.
        let dedupURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("courier-dedup-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: dedupURL) }
        let courierNow = Date()
        let courier = BridgeCourierService(
            now: { courierNow },
            dedupStore: BridgeDropDedupStore(persistsToDisk: false, fileURL: dedupURL)
        )
        courier.bindRelayManager(harness.manager, subscriptionID: "audit-courier-sub")
        courier.bridgeEnabled = { true }
        // No courier timer fires by itself: neither the periodic refresh nor
        // the close of the drop connections after a publish.
        courier.scheduleTimer = { _, _ in }
        let myNoiseKey = Data(repeating: 0x5A, count: 32)
        courier.myNoiseKey = { myNoiseKey }
        courier.localVerifiedPeers = { [] }
        courier.sealEnvelope = { content, messageID, recipientKey in
            let tag = CourierEnvelope.candidateTags(noiseStaticKey: recipientKey, around: Date()).first
                ?? Data(repeating: 0xAA, count: 16)
            return CourierEnvelope(
                recipientTag: tag,
                expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
                ciphertext: Data("\(messageID):\(content)".utf8)
            )
        }

        let dmAndGeoConnected = await TestHelpers.waitUntil(
            {
                harness.manager.isDMRelayConnected
                    && harness.sessionRegistry.connection(context: .nostrDM, url: sharedRelay) != nil
                    && harness.sessionRegistry.connection(context: .nostrGeo("9q8yy"), url: sharedRelay) != nil
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(dmAndGeoConnected)

        // The courier watches its own tags of yesterday and today, each in a context of its own.
        let watchContexts = BridgeCourierService.watchedDays(around: courierNow)
            .map { BridgeCourierService.watchIsolationContext("own-\($0)") }
        courier.refresh()
        let courierWatching = await TestHelpers.waitUntil(
            {
                watchContexts.allSatisfy {
                    harness.sessionRegistry.connection(context: $0, url: sharedRelay)?.sentSubscriptionIDs().count == 1
                }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(courierWatching)

        let dmConn = try #require(harness.sessionRegistry.connection(context: .nostrDM, url: sharedRelay))
        let geoConn = try #require(harness.sessionRegistry.connection(context: .nostrGeo("9q8yy"), url: sharedRelay))
        let watchConns = try watchContexts.map {
            try #require(harness.sessionRegistry.connection(context: $0, url: sharedRelay))
        }

        // Distinct WebSocket instances on the exact same relay URL across all scopes!
        #expect(dmConn !== geoConn)
        #expect(watchConns.allSatisfy { $0 !== dmConn && $0 !== geoConn })
        #expect(harness.manager.debugActivePoolContexts(for: sharedRelay) == Set([.nostrDM, .nostrGeo("9q8yy")] + watchContexts))

        // Publish a courier drop and confirm it travels ONLY on `courierConn` (not `dmConn`, `geoConn` or a watch connection).
        let dropAccepted = OSAllocatedUnfairLock(initialState: [Bool]())
        let recipientNoiseKey = Data(repeating: 0x77, count: 32)
        courier.depositDrop(
            content: "sealed drop payload",
            messageID: "drop-msg-1",
            recipientNoiseKey: recipientNoiseKey
        ) { accepted in
            dropAccepted.withLock { $0.append(accepted) }
        }

        let dropSentOnCourier = await TestHelpers.waitUntil(
            { harness.sessionRegistry.connection(context: .nostrCourier, url: sharedRelay)?.sentEventIDs().count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(dropSentOnCourier)
        let courierConn = try #require(harness.sessionRegistry.connection(context: .nostrCourier, url: sharedRelay))
        #expect(dmConn !== courierConn)
        #expect(geoConn !== courierConn)
        #expect(watchConns.allSatisfy { $0 !== courierConn && $0.sentEventIDs().isEmpty })
        #expect(courierConn.sentSubscriptionIDs().isEmpty)
        #expect(dmConn.sentEventIDs().isEmpty)
        #expect(geoConn.sentEventIDs().isEmpty)

        let dropEventID = try #require(courierConn.sentEventIDs().first)
        try courierConn.emitOK(eventID: dropEventID, success: true, reason: "ok")
        let dropConfirmed = await TestHelpers.waitUntil(
            { dropAccepted.withLock { $0 == [true] } },
            timeout: TestConstants.settleTimeout
        )
        #expect(dropConfirmed)

        // Cross-pool injection guard: a hostile event claiming `chat-messages`
        // arriving on the `.nostrGeo("9q8yy")` socket is dropped before handler delivery.
        let forgedCrossPoolEvent = try makeSignedTextEvent(
            content: "cross-pool spoof",
            kind: .giftWrap,
            tags: [["p", accountIdentity.publicKeyHex]]
        )
        try geoConn.emitEvent(subscriptionID: "chat-messages", event: forgedCrossPoolEvent)
        try? await Task.sleep(nanoseconds: 40_000_000)
        #expect(dmReceived.withLock { $0.isEmpty })

        // Genuine event arriving on `.nostrDM` delivers to `chat-messages`.
        let genuineDMEvent = try makeSignedTextEvent(
            content: "genuine dm",
            kind: .giftWrap,
            tags: [["p", accountIdentity.publicKeyHex]]
        )
        try dmConn.emitEvent(subscriptionID: "chat-messages", event: genuineDMEvent)
        let dmDelivered = await TestHelpers.waitUntil(
            { dmReceived.withLock { $0 == [genuineDMEvent.id] } },
            timeout: TestConstants.settleTimeout
        )
        #expect(dmDelivered)

        // Switching away from `"9q8yy"` to `.mesh` immediately closes `geoConn`
        // and evicts `.nostrGeo("9q8yy")` while keeping `.nostrDM` and the courier contexts open!
        subscriptionManager.switchLocationChannel(to: .mesh)
        #expect(geoConn.cancelCount >= 1)
        #expect(harness.evictedContexts.withLock { $0.contains(.nostrGeo("9q8yy")) })
        #expect(harness.manager.debugActivePoolContexts(for: sharedRelay) == Set([.nostrDM, .nostrCourier] + watchContexts))
        #expect(dmConn.cancelCount == 0)
        #expect(courierConn.cancelCount == 0)
        #expect(watchConns.allSatisfy { $0.cancelCount == 0 })

        // Panic wipe closes remaining pools and evicts `.nostrCourier`.
        courier.wipe()
        harness.manager.resetForPanicWipe()
        #expect(dmConn.cancelCount >= 1)
        #expect(courierConn.cancelCount >= 1)
        #expect(harness.evictedContexts.withLock { $0.contains(.nostrCourier) })
        #expect(harness.manager.debugActivePoolContexts(for: sharedRelay).isEmpty)
    }

    @Test("Home Feed follow notes and kind-0 profile lookups use .nostrFeed sockets on the default relays, apart from the .nostrDM inbox")
    @MainActor
    func authorKeyedReadsUseFeedPoolOnDefaultRelays() async throws {
        let harness = ContextAwareRelayHarness(customRelays: [])
        let relay = harness.manager
        let relayURL = try #require(relay.defaultRelays.first)
        let account = try NostrIdentity.generate()
        let followed = try NostrIdentity.generate()

        // No explicit context, as the DM inbox, Home Feed and the profile store subscribe.
        let followNotes = OSAllocatedUnfairLock(initialState: [String]())
        relay.subscribe(filter: .giftWrapsFor(pubkey: account.publicKeyHex), id: "chat-messages", handler: { _ in })
        relay.subscribe(
            filter: .authorNotes([followed.publicKeyHex]),
            id: "homefeed-following",
            handler: { event in followNotes.withLock { $0.append(event.id) } }
        )
        relay.subscribe(filter: .authorProfiles([followed.publicKeyHex]), id: "profiles", handler: { _ in })

        let requestsSent = await TestHelpers.waitUntil(
            {
                guard let dm = harness.sessionRegistry.connection(context: .nostrDM, url: relayURL),
                      let feed = harness.sessionRegistry.connection(context: .nostrFeed, url: relayURL) else {
                    return false
                }
                return dm.sentSubscriptionIDs().count == 1 && feed.sentSubscriptionIDs().count == 2
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(requestsSent)
        let dmConn = try #require(harness.sessionRegistry.connection(context: .nostrDM, url: relayURL))
        let feedConn = try #require(harness.sessionRegistry.connection(context: .nostrFeed, url: relayURL))

        // Two sockets on the same relay URL. The followed key is named only on the feed socket.
        #expect(dmConn !== feedConn)
        #expect(dmConn.sentSubscriptionIDs() == ["chat-messages"])
        #expect(Set(feedConn.sentSubscriptionIDs()) == ["homefeed-following", "profiles"])
        #expect(Set(relay.debugActivePoolContexts(for: relayURL)) == [.nostrDM, .nostrFeed])

        // Each pool reports its own connectivity.
        let bothConnected = await TestHelpers.waitUntil(
            { relay.isDMRelayConnected && relay.isFeedRelayConnected },
            timeout: TestConstants.settleTimeout
        )
        #expect(bothConnected)

        // A follow note arrives on the feed socket.
        let note = try NostrProtocol.createPublicTextNote(
            content: "followed post",
            senderIdentity: followed,
            nickname: "alice",
            createdAt: Date()
        )
        try feedConn.emitEvent(subscriptionID: "homefeed-following", event: note)
        let delivered = await TestHelpers.waitUntil(
            { followNotes.withLock { $0 == [note.id] } },
            timeout: TestConstants.settleTimeout
        )
        #expect(delivered)

        relay.disconnect()
        #expect(!relay.isFeedRelayConnected)
    }

    @Test("NostrTransport isolates outbound permanent DMs (.nostrDM) from per-geohash DMs and ACKs (.nostrGeo)")
    @MainActor
    func nostrTransportIsolatesAccountDMsFromGeohashDMs() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let accountIdentity = try NostrIdentity.generate()
        let geoIdentity = try NostrIdentity.generate()
        let recipientIdentity = try NostrIdentity.generate()
        let peerNoiseKey = Data(repeating: 0x31, count: 32)
        let peerID = PeerID(hexData: peerNoiseKey)
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerNoiseKey,
            peerNostrPublicKey: recipientIdentity.npub,
            peerNickname: "Bob",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )

        let dispatchedContexts = OSAllocatedUnfairLock(initialState: [TorURLSession.IsolationContext]())
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [peerNoiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == peerNoiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { accountIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                sendEventIsolated: { _, ctx in
                    dispatchedContexts.withLock { $0.append(ctx) }
                },
                sendEventImmediatelyIsolated: { _, ctx, completion in
                    dispatchedContexts.withLock { $0.append(ctx) }
                    completion(true)
                },
                geohashForIdentity: { id in
                    id.publicKeyHex == geoIdentity.publicKeyHex ? "9q8yy" : nil
                }
            )
        )

        // 1. Account 1:1 DM -> `.nostrDM`
        transport.sendPrivateMessage("account dm", to: peerID, recipientNickname: "Bob", messageID: "pm-1")
        let firstSent = await TestHelpers.waitUntil(
            { dispatchedContexts.withLock { $0.count == 1 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstSent)
        #expect(dispatchedContexts.withLock { $0 } == [.nostrDM])

        // 2. Confirmed Geohash DM -> `.nostrGeo("9q8yy")`
        let geoConfirmed = OSAllocatedUnfairLock(initialState: false)
        transport.sendPrivateMessageGeohashConfirmed(
            content: "geo dm",
            toRecipientHex: recipientIdentity.publicKeyHex,
            from: geoIdentity,
            messageID: "geopm-1"
        ) { accepted in
            geoConfirmed.withLock { $0 = accepted }
        }
        let secondSent = await TestHelpers.waitUntil(
            { dispatchedContexts.withLock { $0.count == 2 } && geoConfirmed.withLock { $0 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(secondSent)
        #expect(dispatchedContexts.withLock { $0 } == [.nostrDM, .nostrGeo("9q8yy")])

        // 3. Unmapped geohash identity ACK still isolates onto a dedicated `.nostrGeo("dm-...")` scope, NEVER `.nostrDM`.
        let unmappedGeoIdentity = try NostrIdentity.generate()
        transport.sendReadReceiptGeohash(
            "geopm-2",
            toRecipientHex: recipientIdentity.publicKeyHex,
            from: unmappedGeoIdentity
        )
        let thirdSent = await TestHelpers.waitUntil(
            { dispatchedContexts.withLock { $0.count == 3 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(thirdSent)
        let thirdContext = try #require(dispatchedContexts.withLock { $0.last })
        #expect(thirdContext != .nostrDM)
        #expect(thirdContext.isDynamicGeohash)
    }

    // MARK: - 2. [#27-C-L1] TorManager Slow Cold Bootstrap (>80s) & Early-Exit Recovery

    @Test("TorManager recovers automatically when live Arti finishes cold bootstrap after initial timeouts AND allows startIfNeeded() restart after early exit")
    @MainActor
    func torManagerSlowColdBootstrapAndEarlyExitRecovery() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-tor-slow-boot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class ControllableArtiState: @unchecked Sendable {
            private let lock = NSLock()
            var startCalls = 0
            var running = false
            var progress: Int32 = 0
            var summary = ""
            var socksReady = false
            var failFirstStartWithEarlyExit = true

            func onStart() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                startCalls += 1
                if failFirstStartWithEarlyExit {
                    failFirstStartWithEarlyExit = false
                    running = false
                    progress = 0
                    summary = "Error [TorDirectoryError]: transient cold failure"
                    socksReady = false
                    return 0
                }
                running = true
                progress = 30
                summary = "Downloading consensus"
                socksReady = false
                return 0
            }

            func completeColdBootstrap() {
                lock.lock()
                progress = 100
                summary = "Ready"
                socksReady = true
                lock.unlock()
            }

            func snapshot() -> (startCalls: Int, running: Bool, progress: Int32, summary: String, socksReady: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (startCalls, running, progress, summary, socksReady)
            }
        }

        let state = ControllableArtiState()
        let runtime = ArtiRuntime(
            start: { _, _ in state.onStart() },
            stop: { 0 },
            isRunning: { state.snapshot().running ? 1 : 0 },
            bootstrapProgress: { state.snapshot().progress },
            bootstrapSummary: { state.snapshot().summary },
            probeSocks: { _ in state.snapshot().socksReady },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 0.05,
            socksProbeTimeout: 0.06,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 5_000_000
        )

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        // Phase A: Early exit leaves Arti stopped (`isRunning == 0`), resetting `didStart`
        // so a subsequent `startIfNeeded()` can automatically restart!
        manager.startIfNeeded()
        let earlyStalled = await TestHelpers.waitUntil(
            { manager.bootstrapDidStall && !manager.isStarting },
            timeout: TestConstants.settleTimeout
        )
        try #require(earlyStalled)
        #expect(state.snapshot().startCalls == 1)
        #expect(!manager.isReady)

        // Phase B: Calling `startIfNeeded()` starts Arti #2, which stalls past both
        // initial deadlines (`bootstrapTimeout` & `socksProbeTimeout`) while `isRunning == 1`.
        manager.startIfNeeded()
        let secondStalled = await TestHelpers.waitUntil(
            { state.snapshot().startCalls == 2 && manager.bootstrapDidStall && !manager.isStarting },
            timeout: TestConstants.settleTimeout
        )
        try #require(secondStalled)
        #expect(!manager.isReady)

        // Live Arti finishes bootstrapping after initial timeouts -> `TorManager`
        // detects readiness without stranding or restarting the live Arti client!
        state.completeColdBootstrap()
        let ready = await TestHelpers.waitUntil(
            { manager.isReady && !manager.bootstrapDidStall },
            timeout: TestConstants.settleTimeout
        )
        #expect(ready)
        #expect(state.snapshot().startCalls == 2)
    }

    // MARK: - 3. [#14-L1] QR Verification Wedge Recovery, v==1 Validation & Fingerprint Binding

    @Test("VerificationQR.fromURL enforces v == 1 and ChatVerificationCoordinator recovers from lost BLE packets and enforces Noise key fingerprint match")
    @MainActor
    func qrVerificationValidationRescanRecoveryAndFingerprintAssertion() throws {
        // 1. `VerificationQR.fromURL` version check (`v == 1` only).
        let validURL = try #require(
            URL(string: "bitchat://verify?v=1&noise=aa&sign=bb&nick=alice&ts=1700000000&nonce=cc&sig=dd")
        )
        let v0URL = try #require(
            URL(string: "bitchat://verify?v=0&noise=aa&sign=bb&nick=alice&ts=1700000000&nonce=cc&sig=dd")
        )
        let v2URL = try #require(
            URL(string: "bitchat://verify?v=2&noise=aa&sign=bb&nick=alice&ts=1700000000&nonce=cc&sig=dd")
        )
        #expect(VerificationService.VerificationQR.fromURL(validURL)?.v == 1)
        #expect(VerificationService.VerificationQR.fromURL(v0URL) == nil)
        #expect(VerificationService.VerificationQR.fromURL(v2URL) == nil)

        // 2. Re-scanning QR after a sent challenge (`sent == true`, e.g. lost BLE packet),
        //    after peer disconnect, or after pending timeout replaces & resends cleanly.
        let peerTransport = MockTransport()
        VerificationService.shared.configure(with: peerTransport)
        let peerNoiseKey = peerTransport.noiseStaticPublicKeyData()
        let peerSignKey = peerTransport.noiseSigningPublicKeyData()
        let peerFingerprint = peerNoiseKey.sha256Fingerprint()
        let peerID = PeerID(publicKey: peerNoiseKey)

        let qr = VerificationService.VerificationQR(
            v: 1,
            noiseKeyHex: peerNoiseKey.hexEncodedString(),
            signKeyHex: peerSignKey.hexEncodedString(),
            npub: nil,
            nickname: "alice",
            ts: Int64(Date().timeIntervalSince1970),
            nonceB64: "bm9uY2U",
            sigHex: ""
        )

        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let verifContext = VerificationAuditMockContext()
        verifContext.unifiedPeers = [BitchatPeer(peerID: peerID, noisePublicKey: peerNoiseKey, nickname: "alice")]
        verifContext.establishedSessions = [peerID]
        verifContext.fingerprintsByPeerID[peerID] = peerFingerprint

        let coordinator = ChatVerificationCoordinator(
            context: verifContext,
            now: { currentTime },
            pendingVerificationTimeout: 20.0
        )

        // First scan sends challenge #1 (`sent == true`).
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(verifContext.sentChallenges.count == 1)
        let firstNonce = try #require(verifContext.sentChallenges.first?.nonceA)

        // Challenge #1's BLE packet was lost! User re-scans the QR code -> must
        // replace the pending entry with a fresh nonce and send challenge #2!
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(verifContext.sentChallenges.count == 2)
        let secondNonce = try #require(verifContext.sentChallenges.last?.nonceA)
        #expect(secondNonce != firstNonce)

        // Disconnect clears pending state; pre-handshake timeout expiry also allows re-triggering.
        coordinator.handlePeerDisconnected(peerID)
        verifContext.establishedSessions.remove(peerID)
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(verifContext.triggeredHandshakes.count == 1)
        // Fresh pre-handshake scan within 20s still coalesces:
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(verifContext.triggeredHandshakes.count == 1)
        // Advancing clock past 20s expires stale pre-handshake entry so re-scan retries handshake:
        currentTime = currentTime.addingTimeInterval(25.0)
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(verifContext.triggeredHandshakes.count == 2)

        // 3. `handleVerifyResponsePayload` asserts `Data(hexString: pending.noiseKeyHex)?.sha256Fingerprint() == fingerprint`!
        verifContext.establishedSessions.insert(peerID)
        #expect(coordinator.beginQRVerification(with: qr))
        let mismatchedChallengeNonce = try #require(verifContext.sentChallenges.last?.nonceA)

        // Session fingerprint for `peerID` has been rebound to a DIFFERENT Noise key -> MUST REJECT!
        let wrongFingerprint = Data(repeating: 0xEE, count: 32).sha256Fingerprint()
        verifContext.fingerprintsByPeerID[peerID] = wrongFingerprint
        let mismatchedRespEncoded = try #require(
            VerificationService.shared.buildVerifyResponse(
                noiseKeyHex: qr.noiseKeyHex,
                nonceA: mismatchedChallengeNonce
            )
        )
        let mismatchedRespPayload = try #require(NoisePayload.decode(mismatchedRespEncoded))
        coordinator.handleVerifyResponsePayload(from: peerID, payload: mismatchedRespPayload.data)
        #expect(verifContext.verifiedFingerprintsMarked.isEmpty)

        // Restore matching session fingerprint and scan + respond again -> MUST VERIFY!
        verifContext.fingerprintsByPeerID[peerID] = peerFingerprint
        #expect(coordinator.beginQRVerification(with: qr))
        let validChallengeNonce = try #require(verifContext.sentChallenges.last?.nonceA)
        let validRespEncoded = try #require(
            VerificationService.shared.buildVerifyResponse(
                noiseKeyHex: qr.noiseKeyHex,
                nonceA: validChallengeNonce
            )
        )
        let validRespPayload = try #require(NoisePayload.decode(validRespEncoded))
        coordinator.handleVerifyResponsePayload(from: peerID, payload: validRespPayload.data)
        #expect(verifContext.verifiedFingerprintsMarked == [peerFingerprint])
    }

    // MARK: - 4. [#27-C-M3 / C12] Vouch Signing-Key Binding & Conflict Rejection

    @Test("ChatVouchCoordinator binds voucheeSigningKey to defeat TOFU announce spoofing and rejects conflicting vouches")
    @MainActor
    func chatVouchCoordinatorBindsVoucheeSigningKeyAndRejectsConflicts() throws {
        let keychain = PreviewKeychainManager()
        let identityManager = SecureIdentityStateManager(keychain)

        // Alice is a peer we directly verified.
        let alicePeerID = PeerID(str: "1122334455667788")
        let aliceNoiseKey = Data(repeating: 0xA1, count: 32)
        let aliceFingerprint = aliceNoiseKey.sha256Fingerprint()
        let aliceSigningPriv = Curve25519.Signing.PrivateKey()
        identityManager.applyAuthenticatedPeerState(
            fingerprint: aliceFingerprint,
            noisePublicKey: aliceNoiseKey,
            signingPublicKey: aliceSigningPriv.publicKey.rawRepresentation,
            markPrivateMediaCapable: false
        )
        identityManager.setVerified(fingerprint: aliceFingerprint, verified: true)

        // Bob is an unseen peer whom Alice verified.
        let bobNoiseKey = Data(repeating: 0xB2, count: 32)
        let bobFingerprint = bobNoiseKey.sha256Fingerprint()
        let bobFingerprintData = try #require(Data(hexString: bobFingerprint))
        let bobSigningPriv = Curve25519.Signing.PrivateKey()
        let bobSigningPub = bobSigningPriv.publicKey.rawRepresentation

        let vouchContext = IdentityBackedVouchContext(identityManager: identityManager)
        vouchContext.fingerprintsByPeerID[alicePeerID] = aliceFingerprint
        let coordinator = ChatVouchCoordinator(context: vouchContext)

        let now = Date()
        let bobAttestation = try #require(
            VouchAttestation.build(
                voucheeFingerprint: bobFingerprintData,
                voucheeSigningKey: bobSigningPub,
                timestampMs: UInt64(now.timeIntervalSince1970 * 1000),
                sign: { try? aliceSigningPriv.signature(for: $0) }
            )
        )
        let batchPayload = try #require(VouchAttestation.encodeList([bobAttestation]))
        coordinator.handleVouchPayload(from: alicePeerID, payload: batchPayload, now: now)

        // Vouch recorded AND Bob's Ed25519 signing key is now bound in `identityManager`!
        #expect(identityManager.isVouched(fingerprint: bobFingerprint, now: now))
        #expect(identityManager.authenticatedSigningPublicKey(forFingerprint: bobFingerprint) == bobSigningPub)

        // Attacker Eve attempts a TOFU BLE announce replaying Bob's `bobNoiseKey`
        // signed with Eve's own Ed25519 key -> rejected with `.authenticatedSigningKeyMismatch`!
        let eveSigningPub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let spoofDecision = BLEAnnounceTrustPolicy.evaluate(
            hasSignature: true,
            signatureValid: true,
            existingNoisePublicKey: nil,
            announcedNoisePublicKey: bobNoiseKey,
            existingSigningPublicKey: nil,
            authenticatedSigningPublicKey: identityManager.authenticatedSigningPublicKey(forFingerprint: bobFingerprint),
            announcedSigningPublicKey: eveSigningPub
        )
        #expect(spoofDecision == .reject(.authenticatedSigningKeyMismatch))

        // Genuine Bob's announce carrying `bobSigningPub` -> `.verified`!
        let genuineDecision = BLEAnnounceTrustPolicy.evaluate(
            hasSignature: true,
            signatureValid: true,
            existingNoisePublicKey: nil,
            announcedNoisePublicKey: bobNoiseKey,
            existingSigningPublicKey: nil,
            authenticatedSigningPublicKey: identityManager.authenticatedSigningPublicKey(forFingerprint: bobFingerprint),
            announcedSigningPublicKey: bobSigningPub
        )
        #expect(genuineDecision == .verified)

        // Now test conflicting vouch rejection: Carol already has an authenticated
        // signing key `carolRealPub`; a second verified voucher Dave sends a vouch
        // for Carol attesting `carolSpoofPub != carolRealPub` -> MUST BE REJECTED!
        let carolNoiseKey = Data(repeating: 0xC3, count: 32)
        let carolFingerprint = carolNoiseKey.sha256Fingerprint()
        let carolFingerprintData = try #require(Data(hexString: carolFingerprint))
        let carolRealPub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let carolSpoofPub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        identityManager.bindAuthenticatedSigningPublicKey(carolRealPub, fingerprint: carolFingerprint)

        let conflictingAttestation = try #require(
            VouchAttestation.build(
                voucheeFingerprint: carolFingerprintData,
                voucheeSigningKey: carolSpoofPub,
                timestampMs: UInt64(now.timeIntervalSince1970 * 1000),
                sign: { try? aliceSigningPriv.signature(for: $0) }
            )
        )
        let conflictingPayload = try #require(VouchAttestation.encodeList([conflictingAttestation]))
        coordinator.handleVouchPayload(from: alicePeerID, payload: conflictingPayload, now: now)

        #expect(!identityManager.isVouched(fingerprint: carolFingerprint, now: now))
        #expect(identityManager.authenticatedSigningPublicKey(forFingerprint: carolFingerprint) == carolRealPub)
    }

    // MARK: - 5. [#18-L1, #18-L2, #18-L3] MessageRouter & BLE Routing Polish

    @Test("MessageRouter.retrySecurePrivateMessagesAfterAuthentication fires onMessageSent and schedules connected failover to Nostr")
    @MainActor
    func authRetryFiresOnMessageSentAndSchedulesConnectedFailover() async throws {
        let peerNoiseKey = Data(repeating: 0x42, count: 32)
        let peerID = PeerID(publicKey: peerNoiseKey)

        let ble = MockTransport()
        let nostr = MockTransport()
        nostr.reachablePeers.insert(peerID)
        nostr.promptDelivery = true

        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.05
        )
        let sentEvents = OSAllocatedUnfairLock(initialState: [String]())
        router.onMessageSent = { messageID, _ in
            sentEvents.withLock { $0.append(messageID) }
        }

        // Queue message while both transports are offline (`sendAttempts == 0`).
        nostr.promptDelivery = false
        nostr.reachablePeers.remove(peerID)
        router.sendPrivate("auth retry failover test", to: peerID, recipientNickname: "Bob", messageID: "auth-msg-1")
        #expect(ble.sentPrivateMessages.isEmpty)
        #expect(sentEvents.withLock { $0.isEmpty })

        // BLE connects & authenticates, and Nostr also comes online.
        ble.connectedPeers.insert(peerID)
        ble.securePeers = [peerID]
        nostr.reachablePeers.insert(peerID)
        nostr.promptDelivery = true

        router.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["auth-msg-1"])
        #expect(sentEvents.withLock { $0.contains("auth-msg-1") })

        // No ACK arrives over BLE -> connected failover timer fires and sends via `nostr`!
        let failedOver = await TestHelpers.waitUntil(
            { nostr.sentPrivateMessages.map(\.messageID) == ["auth-msg-1"] },
            timeout: TestConstants.settleTimeout
        )
        #expect(failedOver)
    }

    @Test("MessageRouter.retryBridgeCourierDeposits hands retained messages to already-connected physical BLE couriers once reachability retention expires")
    @MainActor
    func retryBridgeCourierDepositsHandsOffToAlreadyConnectedPhysicalCouriers() {
        let bobKey = Data(repeating: 0xB8, count: 32)
        let bobID = PeerID(publicKey: bobKey)
        let carolKey = Data(repeating: 0xC9, count: 32)
        let carolID = PeerID(publicKey: carolKey)

        let mesh = PhysicalCourierCaptureTransport()
        // Bob is still inside BLE's 60s reachability retention window (not connected),
        // while verified courier Carol IS already connected!
        mesh.reachablePeers = [bobID, carolID]
        mesh.connectedPeers = [carolID]
        mesh.peerSnapshots = [
            TransportPeerSnapshot(
                peerID: carolID,
                nickname: "Carol",
                isConnected: true,
                noisePublicKey: carolKey,
                lastSeen: Date(),
                isVerified: true
            )
        ]

        let router = MessageRouter(
            transports: [mesh],
            courierDirectory: CourierDirectory(
                noiseKey: { $0 == bobID ? bobKey : nil },
                isTrustedCourier: { $0 == carolKey }
            )
        )
        // Intentionally leave `router.bridgeCourierDeposit = nil` (offline mesh-only)!
        var carriedIDs: [String] = []
        router.onMessageCarried = { msgID, _ in carriedIDs.append(msgID) }

        router.sendPrivate("carry me after retention", to: bobID, recipientNickname: "Bob", messageID: "ret-1")
        #expect(mesh.sentCourierMessages.isEmpty)

        // While Bob is still in retention window, sweep does not courier.
        router.retryBridgeCourierDeposits()
        #expect(mesh.sentCourierMessages.isEmpty)

        // Bob's 60s BLE reachability retention expires (`bobID` no longer reachable);
        // Carol never disconnected/reconnected, so only `retryBridgeCourierDeposits()`
        // can hand Bob's retained message to already-connected Carol!
        mesh.reachablePeers.remove(bobID)
        router.retryBridgeCourierDeposits()

        #expect(mesh.sentCourierMessages.count == 1)
        #expect(mesh.sentCourierMessages.first?.messageID == "ret-1")
        #expect(mesh.sentCourierMessages.first?.couriers == [carolID])
        #expect(carriedIDs == ["ret-1"])
    }

    @Test("BLEService.applyRouteIfAvailable leaves unsigned packets unsigned and re-signs originally signed packets")
    func bleApplyRouteIfAvailablePreservesUnsignedPacketsAndResignsSignedOnes() throws {
        let keychain = PreviewKeychainManager()
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        ble.courierStore = CourierStore(persistsToDisk: false)
        ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

        let hopPeer = PeerID(str: "1111222233334444")
        let destPeer = PeerID(str: "aaaabbbbccccdddd")
        let hopData = try #require(hopPeer.routingData)
        let destData = try #require(destPeer.routingData)

        // Populate a 2-hop v2 topology: myPeerIDData -> hopData -> destData.
        ble.meshTopology.recordObservedVersion(2, for: ble.myPeerIDData)
        ble.meshTopology.recordObservedVersion(2, for: hopData)
        ble.meshTopology.recordObservedVersion(2, for: destData)
        ble.meshTopology.updateNeighbors(for: ble.myPeerIDData, neighbors: [hopData])
        ble.meshTopology.updateNeighbors(for: hopData, neighbors: [ble.myPeerIDData, destData])
        ble.meshTopology.updateNeighbors(for: destData, neighbors: [hopData])

        // 1. Unsigned `noiseEncrypted` packet -> routed v2 packet MUST keep `signature == nil` (saving 64B MTU)!
        let unsignedEncrypted = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: ble.myPeerIDData,
            recipientID: destData,
            timestamp: 1_700_000_000_000,
            payload: Data("ciphertext".utf8),
            signature: nil,
            ttl: 5
        )
        let routedUnsigned = ble.applyRouteIfAvailable(unsignedEncrypted, to: destPeer)
        #expect(routedUnsigned.version == 2)
        #expect(routedUnsigned.route == [hopData])
        #expect(routedUnsigned.signature == nil)

        // 2. Signed `nostrCarrier` packet -> routed v2 packet MUST be re-signed and pass Ed25519 verification!
        let baseCarrier = BitchatPacket(
            type: MessageType.nostrCarrier.rawValue,
            senderID: ble.myPeerIDData,
            recipientID: destData,
            timestamp: 1_700_000_000_001,
            payload: Data("carrier".utf8),
            signature: nil,
            ttl: 5
        )
        let signedCarrier = try #require(ble.noiseService.signPacket(baseCarrier))
        #expect(signedCarrier.signature != nil)

        let routedSigned = ble.applyRouteIfAvailable(signedCarrier, to: destPeer)
        #expect(routedSigned.version == 2)
        #expect(routedSigned.route == [hopData])
        #expect(routedSigned.signature != nil)
        #expect(routedSigned.signature != signedCarrier.signature)
        #expect(
            ble.noiseService.verifyPacketSignature(
                routedSigned,
                publicKey: ble.noiseService.getSigningPublicKeyData()
            )
        )
    }

    @Test("NostrRelayManager protects >8 active .nostrGeo TorURLSession instances from LRU eviction while bounding idle sessions")
    @MainActor
    func nostrRelayManagerProtectsActiveGeohashSessionsBeyondLRUCap() async throws {
        let torSession = TorURLSession(
            socksHost: "127.0.0.1",
            socksPort: 39050,
            maxCachedGeoSessions: TorURLSession.defaultMaxCachedGeoSessions
        )
        torSession.setProxyMode(useTor: true)

        let sessionRegistry = ContextSessionRegistry()
        let capturedSessions = OSAllocatedUnfairLock(initialState: [TorURLSession.IsolationContext: URLSession]())
        let manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { true },
                hasMutualFavorites: { true },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: Just(Set([Data([0x01])])).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.authorized).eraseToAnyPublisher(),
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
                    let underlying = torSession.session(for: context)
                    capturedSessions.withLock { $0[context] = underlying }
                    return sessionRegistry.session(for: context)
                },
                evictSessionForContext: { context in
                    torSession.evictSession(for: context)
                },
                markSessionContextActive: { context in
                    torSession.markContextActive(context)
                },
                markSessionContextIdle: { context in
                    torSession.markContextIdle(context)
                }
            )
        )

        let relayURL = "wss://relay.primal.net"
        let geohashes = (0..<10).map { "9q8y\($0)" }
        for geohash in geohashes {
            manager.subscribe(
                filter: NostrFilter.geohashEphemeral(geohash, since: nil, limit: 10),
                id: "geo-sample-\(geohash)",
                relayUrls: [relayURL],
                isolationContext: .nostrGeo(geohash),
                handler: { _ in }
            )
        }

        let allConnected = await TestHelpers.waitUntil(
            {
                geohashes.allSatisfy { geohash in
                    sessionRegistry.connection(context: .nostrGeo(geohash), url: relayURL) != nil
                }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(allConnected)

        // All 10 active geohash subscriptions exceed `defaultMaxCachedGeoSessions` (8)
        // yet every single URLSession remains cached & live without LRU invalidation.
        #expect(torSession.activeGeohashContextCount == 10)
        #expect(torSession.cachedGeohashSessionCount == 10)
        for geohash in geohashes {
            let context = TorURLSession.IsolationContext.nostrGeo(geohash)
            let original = try #require(capturedSessions.withLock { $0[context] })
            #expect(torSession.session(for: context) === original)
        }

        // Transient idle geohash lookups still evict one another without disturbing active pools.
        let idleFirst = torSession.session(for: .nostrGeo("u4pr0"))
        let idleSecond = torSession.session(for: .nostrGeo("u4pr1"))
        #expect(torSession.session(for: .nostrGeo("u4pr0")) !== idleFirst)
        #expect(torSession.session(for: .nostrGeo("u4pr1")) !== idleSecond)
        for geohash in geohashes {
            let context = TorURLSession.IsolationContext.nostrGeo(geohash)
            let original = try #require(capturedSessions.withLock { $0[context] })
            #expect(torSession.session(for: context) === original)
        }

        // Disconnecting 7 of the 10 geohash pools drops their active holds and evicts
        // their sessions + excess idle entries, leaving the 3 remaining active pools intact.
        for geohash in geohashes.prefix(7) {
            manager.disconnectIsolationContext(.nostrGeo(geohash))
        }
        #expect(torSession.activeGeohashContextCount == 3)
        #expect(torSession.cachedGeohashSessionCount <= TorURLSession.defaultMaxCachedGeoSessions)
        for geohash in geohashes.suffix(3) {
            let context = TorURLSession.IsolationContext.nostrGeo(geohash)
            let original = try #require(capturedSessions.withLock { $0[context] })
            #expect(torSession.session(for: context) === original)
        }

        manager.disconnect()
        #expect(torSession.activeGeohashContextCount == 0)
        #expect(torSession.cachedGeohashSessionCount == 0)
    }

    @Test("GeohashSubscriptionManager.resetForPanic clears desired sampling geohashes and in-flight DM relay list state")
    @MainActor
    func geohashSubscriptionManagerResetForPanicClearsSamplingAndRelayListState() throws {
        let sharedRelay = "wss://relay.primal.net"
        let harness = ContextAwareRelayHarness(customRelays: [])
        let geoContext = MinimalGeohashContext(relayManager: harness.manager)
        let sampledIdentity = try NostrIdentity.generate()
        geoContext.identitiesByGeohash["u4pruy"] = sampledIdentity
        let presence = GeoPresenceTracker(context: geoContext)
        let inbound = NostrInboundPipeline(context: geoContext, presence: presence)
        let subscriptionManager = GeohashSubscriptionManager(
            context: geoContext,
            inbound: inbound,
            presence: presence,
            dependencies: GeohashSubscriptionDependencies(
                defaultRelayManager: { harness.manager },
                closestRelays: { _, _ in [sharedRelay] },
                isTorReady: { true },
                isForeground: { true },
                rebroadcastRelayEvent: { _, _, _ in },
                uplinkViaMesh: { _, _ in false }
            )
        )

        subscriptionManager.beginGeohashSampling(for: ["u4pruy"])
        #expect(Set(geoContext.geoSamplingSubs.values) == ["u4pruy"])

        // Simulate panic wipe clearing context sampling subs and resetting relay + subscription managers.
        _ = geoContext.clearGeoSamplingSubs()
        harness.manager.resetForPanicWipe()
        subscriptionManager.resetForPanic()

        // Post-wipe channel reconciliation must not resurrect pre-wipe sampled geohashes.
        subscriptionManager.switchLocationChannel(to: .mesh)
        #expect(geoContext.geoSamplingSubs.isEmpty)
        #expect(!harness.manager.debugActivePoolContexts(for: sharedRelay).contains(.nostrGeo("u4pruy")))
    }
}

// MARK: - Shared `.nostrGeo` Contexts

/// The four places where `GeohashSubscriptionManager` closes a `.nostrGeo` context.
enum GeoContextDisconnectTrigger: String, CaseIterable, Sendable {
    case leaveChannelToMesh
    case switchToOtherChannel
    case samplingSetChange
    case samplingEnd
}

@Suite("GeohashSubscriptionManager keeps a .nostrGeo context that another subscription uses", .serialized)
struct SharedGeoContextDisconnectTests {
    private static let relayURL = "wss://relay.primal.net"
    private static let place = "9q8yy"
    private static let otherPlace = "9q8yz"
    private static let placeContext = TorURLSession.IsolationContext.nostrGeo(place)

    @MainActor
    private func makeChannels(
        harness: ContextAwareRelayHarness
    ) throws -> (GeohashSubscriptionManager, MinimalGeohashContext) {
        // The caller keeps `geoContext` alive: the subscription manager holds it weakly.
        let geoContext = MinimalGeohashContext(relayManager: harness.manager)
        geoContext.identitiesByGeohash[Self.place] = try NostrIdentity.generate()
        geoContext.identitiesByGeohash[Self.otherPlace] = try NostrIdentity.generate()
        let presence = GeoPresenceTracker(context: geoContext)
        let inbound = NostrInboundPipeline(context: geoContext, presence: presence)
        let manager = GeohashSubscriptionManager(
            context: geoContext,
            inbound: inbound,
            presence: presence,
            dependencies: GeohashSubscriptionDependencies(
                defaultRelayManager: { harness.manager },
                closestRelays: { _, _ in [Self.relayURL] },
                isTorReady: { true },
                isForeground: { true },
                rebroadcastRelayEvent: { _, _, _ in },
                uplinkViaMesh: { _, _ in false }
            )
        )
        return (manager, geoContext)
    }

    /// Puts the manager's own subscriptions into `.nostrGeo(place)`.
    @MainActor
    private func enter(
        _ trigger: GeoContextDisconnectTrigger,
        channels: GeohashSubscriptionManager,
        geoContext: MinimalGeohashContext
    ) throws {
        switch trigger {
        case .leaveChannelToMesh, .switchToOtherChannel:
            channels.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: Self.place)))
            try #require(geoContext.currentGeohash == Self.place)
        case .samplingSetChange, .samplingEnd:
            channels.beginGeohashSampling(for: [Self.place])
            try #require(geoContext.geoSamplingSubs.values.contains(Self.place))
        }
    }

    /// Removes them again through one of the four disconnect call sites.
    @MainActor
    private func fire(_ trigger: GeoContextDisconnectTrigger, channels: GeohashSubscriptionManager) {
        switch trigger {
        case .leaveChannelToMesh:
            channels.switchLocationChannel(to: .mesh)
        case .switchToOtherChannel:
            channels.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: Self.otherPlace)))
        case .samplingSetChange:
            channels.beginGeohashSampling(for: [Self.otherPlace])
        case .samplingEnd:
            channels.endGeohashSampling()
        }
    }

    @MainActor
    private func placeConnection(harness: ContextAwareRelayHarness) async throws -> IsolatedMockConnection {
        let connected = await TestHelpers.waitUntil(
            { harness.sessionRegistry.connection(context: Self.placeContext, url: Self.relayURL) != nil },
            timeout: TestConstants.settleTimeout
        )
        try #require(connected)
        return try #require(harness.sessionRegistry.connection(context: Self.placeContext, url: Self.relayURL))
    }

    @Test("A context with no other subscription is still closed", arguments: GeoContextDisconnectTrigger.allCases)
    @MainActor
    func closesUnusedContext(_ trigger: GeoContextDisconnectTrigger) async throws {
        let harness = ContextAwareRelayHarness(customRelays: [])
        let (channels, geoContext) = try makeChannels(harness: harness)
        #expect(!harness.manager.hasRegisteredSubscriptions(in: Self.placeContext))

        try enter(trigger, channels: channels, geoContext: geoContext)
        #expect(harness.manager.hasRegisteredSubscriptions(in: Self.placeContext))
        let connection = try await placeConnection(harness: harness)

        fire(trigger, channels: channels)

        #expect(!harness.manager.hasRegisteredSubscriptions(in: Self.placeContext))
        #expect(connection.cancelCount >= 1)
        #expect(harness.evictedContexts.withLock { $0.contains(Self.placeContext) })

        channels.endGeohashSampling()
        harness.manager.disconnect()
    }

    @Test("A context that another subscription uses stays open", arguments: GeoContextDisconnectTrigger.allCases)
    @MainActor
    func keepsContextWithOtherSubscription(_ trigger: GeoContextDisconnectTrigger) async throws {
        let harness = ContextAwareRelayHarness(customRelays: [])
        let (channels, geoContext) = try makeChannels(harness: harness)
        try enter(trigger, channels: channels, geoContext: geoContext)

        // Another owner subscribes for the same place, as a Place Feed does:
        // no explicit context, so the relay manager resolves it from the filter.
        let otherID = "place-feed"
        harness.manager.subscribe(
            filter: .geohashFeed([Self.place], since: nil, limit: 10),
            id: otherID,
            relayUrls: [Self.relayURL],
            handler: { _ in }
        )
        try #require(harness.manager.hasRegisteredSubscription(id: otherID))
        let connection = try await placeConnection(harness: harness)

        fire(trigger, channels: channels)

        #expect(harness.manager.hasRegisteredSubscription(id: otherID))
        #expect(harness.manager.hasRegisteredSubscriptions(in: Self.placeContext))
        #expect(connection.cancelCount == 0)
        #expect(!harness.evictedContexts.withLock { $0.contains(Self.placeContext) })

        // Once the other owner is gone, the same call site closes the context.
        harness.manager.unsubscribe(id: otherID)
        try enter(trigger, channels: channels, geoContext: geoContext)
        fire(trigger, channels: channels)
        #expect(connection.cancelCount >= 1)
        #expect(harness.evictedContexts.withLock { $0.contains(Self.placeContext) })

        channels.endGeohashSampling()
        harness.manager.disconnect()
    }

    @Test("A saved place still gets new posts after the app goes to the background and returns")
    @MainActor
    func savedPlaceNotesSurviveBackgroundSamplingEnd() async throws {
        let harness = ContextAwareRelayHarness(customRelays: [])
        let relay = harness.manager
        let (channels, geoContext) = try makeChannels(harness: harness)

        // A saved place is in the sampling set while the user is on Mesh.
        channels.beginGeohashSampling(for: [Self.place])
        try #require(geoContext.geoSamplingSubs.values.contains(Self.place))

        // Home Feed holds a notes manager for the same place.
        var notesIDs: [String] = []
        let placeIdentity = try NostrIdentity.generate()
        let notes = LocationNotesManager(
            geohash: Self.place,
            dependencies: LocationNotesDependencies(
                relayLookup: { _, _ in [Self.relayURL] },
                subscribe: { filter, id, relays, handler, onEOSE in
                    notesIDs.append(id)
                    relay.subscribe(
                        filter: filter,
                        id: id,
                        relayUrls: relays,
                        allowsEOSEGrace: true,
                        handler: handler,
                        onEOSE: onEOSE
                    )
                },
                unsubscribe: { relay.unsubscribe(id: $0) },
                sendEvent: { _, _ in },
                deriveIdentity: { _ in placeIdentity },
                now: { Date() }
            )
        )
        let notesID = try #require(notesIDs.last)
        try #require(relay.hasRegisteredSubscription(id: notesID))

        func placePost(_ content: String) throws -> NostrEvent {
            try NostrProtocol.createGeohashTextNote(
                content: content,
                geohash: Self.place,
                senderIdentity: try NostrIdentity.generate(),
                nickname: "alice",
                createdAt: Date()
            )
        }

        let firstConnection = try await placeConnection(harness: harness)
        let before = try placePost("before the background")
        try firstConnection.emitEvent(subscriptionID: notesID, event: before)
        let loaded = await TestHelpers.waitUntil(
            { notes.notes.map(\.id) == [before.id.lowercased()] },
            timeout: TestConstants.settleTimeout
        )
        try #require(loaded)

        // Background, in the order of `AppRuntime.handleScenePhaseChange(.background)`.
        channels.endGeohashSampling()
        relay.disconnect()
        #expect(relay.hasRegisteredSubscription(id: notesID))

        // Foreground: the relays are reset and sampling starts again.
        relay.resetAllConnections()
        channels.beginGeohashSampling(for: [Self.place])
        let reconnected = await TestHelpers.waitUntil(
            {
                guard let current = harness.sessionRegistry.connection(context: Self.placeContext, url: Self.relayURL) else {
                    return false
                }
                return current !== firstConnection
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(reconnected)
        let secondConnection = try #require(
            harness.sessionRegistry.connection(context: Self.placeContext, url: Self.relayURL)
        )

        let after = try placePost("after the foreground")
        try secondConnection.emitEvent(subscriptionID: notesID, event: after)
        let arrived = await TestHelpers.waitUntil(
            { notes.notes.contains { $0.id == after.id.lowercased() } },
            timeout: TestConstants.settleTimeout
        )
        #expect(arrived)
        #expect(notesIDs.count == 1)

        notes.cancel()
        channels.endGeohashSampling()
        relay.disconnect()
    }
}

// MARK: - Test Doubles & Harnesses

private func makeSignedTextEvent(
    content: String,
    kind: NostrProtocol.EventKind = .textNote,
    tags: [[String]] = []
) throws -> NostrEvent {
    let identity = try NostrIdentity.generate()
    let event = NostrEvent(
        pubkey: identity.publicKeyHex,
        createdAt: Date(),
        kind: kind,
        tags: tags,
        content: content
    )
    return try event.sign(with: identity.schnorrSigningKey())
}

@MainActor
private final class ContextAwareRelayHarness {
    let sessionRegistry = ContextSessionRegistry()
    let evictedContexts = OSAllocatedUnfairLock(initialState: [TorURLSession.IsolationContext]())
    let manager: NostrRelayManager

    init(customRelays: [String]) {
        let registry = self.sessionRegistry
        let evicted = self.evictedContexts
        self.manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { true },
                hasMutualFavorites: { true },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: Just(Set([Data([0x01])])).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.authorized).eraseToAnyPublisher(),
                torEnforced: { true },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { registry.session(for: .nostrDM) },
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { customRelays },
                makeSessionForContext: { context in
                    registry.session(for: context)
                },
                evictSessionForContext: { context in
                    evicted.withLock { $0.append(context) }
                }
            )
        )
    }
}

private final class ContextSessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [TorURLSession.IsolationContext: IsolatedMockSession] = [:]

    func session(for context: TorURLSession.IsolationContext) -> IsolatedMockSession {
        lock.withLock {
            if let existing = sessions[context] { return existing }
            let created = IsolatedMockSession()
            sessions[context] = created
            return created
        }
    }

    func connection(context: TorURLSession.IsolationContext, url: String) -> IsolatedMockConnection? {
        lock.withLock {
            sessions[context]?.latestConnection(for: url)
        }
    }
}

private final class IsolatedMockSession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var connectionsByURL: [String: [IsolatedMockConnection]] = [:]

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let conn = IsolatedMockConnection()
            connectionsByURL[url.absoluteString, default: []].append(conn)
            return conn
        }
    }

    func latestConnection(for url: String) -> IsolatedMockConnection? {
        lock.withLock { connectionsByURL[url]?.last }
    }
}

private final class IsolatedMockConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelCount = 0
    private var sentStrings: [String] = []
    private var receiveHandler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    private var queuedInbound: [Result<URLSessionWebSocketTask.Message, Error>] = []

    var cancelCount: Int { lock.withLock { _cancelCount } }

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { _cancelCount += 1 }
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            lock.withLock { sentStrings.append(text) }
        }
        completionHandler(nil)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        let immediate: Result<URLSessionWebSocketTask.Message, Error>? = lock.withLock {
            if !queuedInbound.isEmpty {
                return queuedInbound.removeFirst()
            }
            receiveHandler = completionHandler
            return nil
        }
        if let immediate {
            completionHandler(immediate)
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        pongReceiveHandler(nil)
    }

    func sentEventIDs() -> [String] {
        let snapshot = lock.withLock { sentStrings }
        return snapshot.compactMap { raw -> String? in
            guard let data = raw.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  arr.count >= 2,
                  (arr[0] as? String) == "EVENT",
                  let dict = arr[1] as? [String: Any],
                  let id = dict["id"] as? String else {
                return nil
            }
            return id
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

    func emitEvent(subscriptionID: String, event: NostrEvent) throws {
        let eventData = try JSONEncoder().encode(event)
        let eventObj = try JSONSerialization.jsonObject(with: eventData)
        let data = try JSONSerialization.data(withJSONObject: ["EVENT", subscriptionID, eventObj])
        deliver(.success(.data(data)))
    }

    func emitOK(eventID: String, success: Bool, reason: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["OK", eventID, success, reason])
        deliver(.success(.data(data)))
    }

    private func deliver(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            if let current = receiveHandler {
                receiveHandler = nil
                return current
            }
            queuedInbound.append(result)
            return nil
        }
        handler?(result)
    }
}

@MainActor
private final class MinimalGeohashContext: ChatNostrContext {
    var activeChannel: ChannelID = .mesh
    var currentGeohash: String?
    var geoSubscriptionID: String?
    var geoDmSubscriptionID: String?
    var geoSamplingSubs: [String: String] = [:]
    var lastGeoNotificationAt: [String: Date] = [:]
    var nostrRelayManager: NostrRelayManager?
    var identitiesByGeohash: [String: NostrIdentity] = [:]
    var messages: [BitchatMessage] = []
    var teleportedGeoCount: Int { 0 }
    var isTeleported: Bool = false
    var nostrKeyMapping: [PeerID: String] = [:]
    var geoNicknames: [String: String] = [:]
    let spamFilter = SpamFilter()

    init(relayManager: NostrRelayManager) {
        self.nostrRelayManager = relayManager
    }

    func setGeoChatSubscriptionID(_ id: String?) { geoSubscriptionID = id }
    func setGeoDmSubscriptionID(_ id: String?) { geoDmSubscriptionID = id }
    func addGeoSamplingSub(_ subID: String, forGeohash geohash: String) { geoSamplingSubs[subID] = geohash }
    func removeGeoSamplingSub(_ subID: String) { geoSamplingSubs.removeValue(forKey: subID) }
    func clearGeoSamplingSubs() -> [String] {
        let keys = Array(geoSamplingSubs.keys)
        geoSamplingSubs.removeAll()
        return keys
    }
    func flushPublicMessagePipeline() {}
    func refreshVisibleMessages(from channel: ChannelID?) {}
    func addPublicSystemMessage(_ content: String) {}
    func appendGeohashMessageIfAbsent(_ message: BitchatMessage, toGeohash geohash: String) -> Bool { true }
    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool { true }
    func checkForMentions(_ message: BitchatMessage) {}
    func sendHapticFeedback(for message: BitchatMessage) {}
    func parseMentions(from content: String) -> [String] { [] }
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) { nostrKeyMapping[peerID] = pubkey }
    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date
    ) {}
    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {}
    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {}
    func startPrivateChat(with peerID: PeerID) {}
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        if let id = identitiesByGeohash[geohash] { return id }
        let created = try NostrIdentity.generate()
        identitiesByGeohash[geohash] = created
        return created
    }
    func currentNostrIdentity() -> NostrIdentity? { try? NostrIdentity.generate() }
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool { false }
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String { String(pubkeyHex.prefix(8)) }
    func hasProcessedNostrEvent(_ eventID: String) -> Bool { false }
    var isNostrEventPreloadSettled: Bool { true }
    func waitForNostrEventPreload() async {}
    func recordProcessedNostrEvent(_ eventID: String) {}
    func recordProcessedEphemeralNostrEvent(_ eventID: String) {}
    func clearProcessedNostrEvents() {}
    func startGeoParticipantRefreshTimer() {}
    func stopGeoParticipantRefreshTimer() {}
    func setActiveParticipantGeohash(_ geohash: String?) {}
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool { true }
    func recordGeoParticipant(pubkeyHex: String, geohash: String, seenAt: Date) {}
    func geoParticipantCount(for geohash: String) -> Int { 0 }
    func setGeoNickname(_ nickname: String, forPubkey pubkeyHex: String) { geoNicknames[pubkeyHex.lowercased()] = nickname }
    func markGeoTeleported(_ pubkeyHexLowercased: String) {}
    func clearGeoTeleported(_ pubkeyHexLowercased: String) {}
    func clearTeleportedGeo() {}
    func clearGeoNicknames() {}
    func visibleGeohashPeople() -> [GeoPerson] { [] }
    func isGeohashOutsideRegionalChannels(_ geohash: String) -> Bool { false }
    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? { nil }
    func notifyGeohashActivity(geohash: String, bodyPreview: String) {}
}

@MainActor
private final class VerificationAuditMockContext: ChatVerificationContext {
    var fingerprintsByPeerID: [PeerID: String] = [:]
    var verifiedFingerprints: Set<String> = []
    var unifiedPeers: [BitchatPeer] = []
    var unifiedFavorites: [BitchatPeer] = []
    var establishedSessions: Set<PeerID> = []
    var myNoiseKey = Data(repeating: 0x91, count: 32)
    private(set) var verifiedFingerprintsMarked: [String] = []
    private(set) var sentChallenges: [(peerID: PeerID, noiseKeyHex: String, nonceA: Data)] = []
    private(set) var triggeredHandshakes: [PeerID] = []

    func getFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func persistedVerifiedFingerprints() -> Set<String> { verifiedFingerprints }
    func setIdentityVerified(fingerprint: String, verified: Bool) {
        if verified { verifiedFingerprintsMarked.append(fingerprint) }
    }
    func setStoredVerified(_ fingerprint: String, verified: Bool) {}
    func isVerifiedFingerprint(_ fingerprint: String) -> Bool { verifiedFingerprints.contains(fingerprint) }
    func saveIdentityState() {}
    func vouchToConnectedVerifiedPeers() {}
    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID) {}
    func updateEncryptionStatus(for peerID: PeerID) {}
    func invalidateEncryptionCache(for peerID: PeerID?) {}
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer? { unifiedPeers.first { $0.peerID == peerID } }
    func unifiedFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func resolveNickname(for peerID: PeerID) -> String { "peer" }
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID? { nil }
    func cacheStablePeerID(_ stablePeerID: PeerID, for shortPeerID: PeerID) {}
    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {}
    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? { nil }
    func noiseStaticPublicKeyData() -> Data { myNoiseKey }
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool { establishedSessions.contains(peerID) }
    func triggerHandshake(with peerID: PeerID) { triggeredHandshakes.append(peerID) }
    func retrySecurePrivateMessagesAfterAuthentication(for peerIDAliases: [PeerID]) {}
    func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID]) {}
    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        sentChallenges.append((peerID, noiseKeyHex, nonceA))
    }
    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {}
    func postLocalNotification(title: String, body: String, identifier: String) {}
}

@MainActor
private final class IdentityBackedVouchContext: ChatVouchContext {
    let identityManager: SecureIdentityStateManager
    var fingerprintsByPeerID: [PeerID: String] = [:]
    private let localSigningKey = Curve25519.Signing.PrivateKey()

    init(identityManager: SecureIdentityStateManager) {
        self.identityManager = identityManager
    }

    func getFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func isVerifiedFingerprint(_ fingerprint: String) -> Bool { identityManager.isVerified(fingerprint: fingerprint) }
    func signingKey(forFingerprint fingerprint: String) -> Data? { identityManager.signingPublicKey(forFingerprint: fingerprint) }
    func authenticatedSigningKey(forFingerprint fingerprint: String) -> Data? {
        identityManager.authenticatedSigningPublicKey(forFingerprint: fingerprint)
    }
    func bindVouchedSigningKey(_ signingKey: Data, forFingerprint fingerprint: String) {
        identityManager.bindVouchedSigningPublicKey(signingKey, fingerprint: fingerprint)
    }
    func recentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String] {
        identityManager.mostRecentlyVerifiedFingerprints(limit: limit, excluding: fingerprint)
    }
    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool {
        identityManager.recordVouch(
            voucheeFingerprint: voucheeFingerprint,
            voucherFingerprint: voucherFingerprint,
            timestamp: timestamp
        )
    }
    func lastVouchBatchSent(to fingerprint: String) -> Date? { identityManager.lastVouchBatchSent(to: fingerprint) }
    func markVouchBatchSent(to fingerprint: String, at date: Date) {
        identityManager.markVouchBatchSent(to: fingerprint, at: date)
    }
    func peerCapabilities(for peerID: PeerID) -> PeerCapabilities { [.vouch] }
    func connectedPeerIDs() -> [PeerID] { Array(fingerprintsByPeerID.keys) }
    func addPeerAuthenticatedObserver(_ handler: @escaping (PeerID, String) -> Void) {}
    func noiseSignData(_ data: Data) -> Data? { try? localSigningKey.signature(for: data) }
    func sendVouchAttestations(_ payload: Data, to peerID: PeerID) {}
    func notifyPeerTrustChanged() {}
}

private final class PhysicalCourierCaptureTransport: Transport, MeshCourierTransporting, @unchecked Sendable {
    weak var eventDelegate: TransportEventDelegate?
    weak var peerEventsDelegate: TransportPeerEventsDelegate?
    var myPeerID = PeerID(str: "0000000000000001")
    var reachablePeers: Set<PeerID> = []
    var connectedPeers: Set<PeerID> = []
    var peerSnapshots: [TransportPeerSnapshot] = []
    var sentCourierMessages: [(content: String, messageID: String, recipientKey: Data, couriers: [PeerID])] = []

    func startServices() {}
    func stopServices() {}
    func emergencyDisconnectAll() {}
    func isPeerConnected(_ peerID: PeerID) -> Bool { connectedPeers.contains(peerID) }
    func isPeerReachable(_ peerID: PeerID) -> Bool { reachablePeers.contains(peerID) }
    func peerNickname(peerID: PeerID) -> String? { nil }
    func getPeerNicknames() -> [PeerID: String] { [:] }
    func currentPeerSnapshots() -> [TransportPeerSnapshot] { peerSnapshots }
    func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {}
    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {}
    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {}
    func sendDeliveryAck(for messageID: String, to peerID: PeerID) {}

    func sendCourierMessage(
        _ content: String,
        messageID: String,
        recipientNoiseKey: Data,
        via courierPeerIDs: [PeerID]
    ) -> Bool {
        sentCourierMessages.append((content, messageID, recipientNoiseKey, courierPeerIDs))
        return true
    }
}
