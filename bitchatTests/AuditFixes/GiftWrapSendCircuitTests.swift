//
// GiftWrapSendCircuitTests.swift
// bitchatTests
//
// A gift wrap is signed by a one-time key, so the event does not name its
// sender. The relay connection it travels on can: a relay that sees a wrap
// arrive on the connection that asked for one account's own wraps (`#p`)
// knows who sent it. These tests pin the rule that an outgoing wrap never
// shares a relay connection, and so never a Tor circuit, with a subscription
// that names this device's own key.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import os
import Testing
@testable import Tor
@testable import bitchat

@Suite("Outgoing gift wraps keep off the connection that reads the inbox")
struct GiftWrapSendCircuitTests {

    @Test("An account wrap is published on a connection that never asked for the account's own wraps")
    @MainActor
    func accountWrapsNeverShareAConnectionWithTheInboxSubscription() async throws {
        let harness = WrapRelayHarness()
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        // The three ways a wrap reaches the relay manager: a confirmed send
        // and a queued send in the account context, and a send with no context.
        let confirmed = try NostrProtocol.createPrivateMessage(
            content: "confirmed", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        let queued = try NostrProtocol.createPrivateMessage(
            content: "queued", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        let untagged = try NostrProtocol.createPrivateMessage(
            content: "untagged", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        let accepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        harness.manager.sendEventImmediately(confirmed, isolationContext: .nostrDM) { result in
            accepted.withLock { $0 = result }
        }
        harness.manager.sendEvent(queued, isolationContext: .nostrDM)
        harness.manager.sendEvent(untagged)

        let published = await TestHelpers.waitUntil(
            { [confirmed, queued, untagged].allSatisfy { harness.registry.isPublished($0.id) } },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)

        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
        let wrapConnections = harness.registry.connections(publishing: confirmed.id)
        #expect(wrapConnections.allSatisfy { $0.requestIDs().isEmpty })
        // A different isolation context is a different Tor circuit.
        #expect(wrapConnections.allSatisfy { $0.context != .nostrDM })

        // The relay's answer on the wrap connection confirms the send.
        let answering = try #require(wrapConnections.first)
        try answering.emitOK(eventID: confirmed.id, accepted: true)
        let confirmedByRelay = await TestHelpers.waitUntil(
            { accepted.withLock { $0 } == true },
            timeout: TestConstants.settleTimeout
        )
        #expect(confirmedByRelay)
    }

    @Test("A location DM wrap is published apart from the subscription for that location identity's wraps")
    @MainActor
    func geohashWrapsNeverShareAConnectionWithTheGeohashInboxSubscription() async throws {
        let harness = WrapRelayHarness()
        let geoIdentity = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let geoContext = TorURLSession.IsolationContext.nostrGeo("9q8yy")
        try await harness.openInbox(for: geoIdentity, id: "dm-geo", context: geoContext)

        let wrap = try NostrProtocol.createPrivateMessage(
            content: "geo dm", recipientPubkey: peer.publicKeyHex, senderIdentity: geoIdentity
        )
        harness.manager.sendEvent(wrap, isolationContext: geoContext)

        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(wrap.id) },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)

        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: geoIdentity)
        let wrapConnections = harness.registry.connections(publishing: wrap.id)
        #expect(wrapConnections.allSatisfy { $0.requestIDs().isEmpty })
        #expect(wrapConnections.allSatisfy { $0.context != geoContext && $0.context != .nostrDM })
    }

    @Test("A wrap waits for its own connection and goes out there once it opens")
    @MainActor
    func wrapWaitsForItsOwnConnectionInsteadOfUsingTheInboxSocket() async throws {
        // Every connection except the inbox pool stalls its opening handshake.
        let harness = WrapRelayHarness(stallsHandshake: { $0 != .nostrDM })
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        let wrap = try NostrProtocol.createPrivateMessage(
            content: "slow relay", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        let accepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        harness.manager.sendEventImmediately(wrap, isolationContext: .nostrDM) { result in
            accepted.withLock { $0 = result }
        }

        // The inbox pool is connected and the wrap's own pool is not: the wrap waits.
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
        let opening = harness.registry.allConnections().filter { $0.context != .nostrDM }
        try #require(!opening.isEmpty)
        #expect(!harness.registry.isPublished(wrap.id))
        #expect(accepted.withLock { $0 } == nil)

        opening.forEach { $0.completeHandshake() }
        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(wrap.id) },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)

        let answering = try #require(harness.registry.connections(publishing: wrap.id).first)
        try answering.emitOK(eventID: wrap.id, accepted: true)
        let confirmedByRelay = await TestHelpers.waitUntil(
            { accepted.withLock { $0 } == true },
            timeout: TestConstants.settleTimeout
        )
        #expect(confirmedByRelay)
    }

    @Test("A wrap whose own connection never opens fails and is not sent on the inbox socket")
    @MainActor
    func wrapFailsVisiblyWhenItsOwnConnectionNeverOpens() async throws {
        let harness = WrapRelayHarness(stallsHandshake: { $0 != .nostrDM })
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        let wrap = try NostrProtocol.createPrivateMessage(
            content: "dead relay", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        let accepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        harness.manager.sendEventImmediately(wrap, isolationContext: .nostrDM) { result in
            accepted.withLock { $0 = result }
        }

        // The relay never answers: the confirmed-send deadline reports the failure.
        harness.scheduler.runPending(delay: TransportConfig.nostrConfirmedSendAckTimeoutSeconds)
        let failed = await TestHelpers.waitUntil(
            { accepted.withLock { $0 } == false },
            timeout: TestConstants.settleTimeout
        )
        #expect(failed)
        #expect(!harness.registry.isPublished(wrap.id))
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
    }

    @Test("A copy addressed to the account's own key travels apart from the inbox and from wraps to other people")
    @MainActor
    func copyToOwnKeyTravelsApartFromWrapsToOtherPeople() async throws {
        let harness = WrapRelayHarness()
        let manager = harness.manager
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        let keychain = MockKeychain()
        let peerNoiseKey = Data(repeating: 0x42, count: 32)
        let peerID = PeerID(hexData: peerNoiseKey)
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerNoiseKey,
            peerNostrPublicKey: peer.npub,
            peerNickname: "peer",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        // Wired to the relay manager as `NostrTransport.Dependencies.live` wires it.
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [peerNoiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == peerNoiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { account },
                registerPendingGiftWrap: { _ in },
                sendEvent: { manager.sendEvent($0, isolationContext: .nostrDM) },
                sendEventImmediately: { event, completion in
                    manager.sendEventImmediately(event, isolationContext: .nostrDM, completion: completion)
                },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                sendEventIsolated: { event, context in
                    manager.sendEvent(event, isolationContext: context)
                },
                sendEventImmediatelyIsolated: { event, context, completion in
                    manager.sendEventImmediately(event, isolationContext: context, completion: completion)
                }
            )
        )
        // A linked device: each accepted message is followed by a copy to the account's own key.
        transport.shouldPublishMultiDeviceSelfCopies = { _ in true }

        transport.sendPrivateMessageConfirmed("hello", to: peerID, messageID: "m-1", timestamp: nil) { _, _ in }

        let messagePublished = await TestHelpers.waitUntil(
            { !harness.registry.wraps(to: peer).isEmpty },
            timeout: TestConstants.settleTimeout
        )
        try #require(messagePublished)
        let message = try #require(harness.registry.wraps(to: peer).first)
        let answering = try #require(harness.registry.connections(publishing: message.id).first)
        try answering.emitOK(eventID: message.id, accepted: true)

        let copyPublished = await TestHelpers.waitUntil(
            { !harness.registry.wraps(to: account).isEmpty },
            timeout: TestConstants.settleTimeout
        )
        try #require(copyPublished)

        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
        // A connection that carries both would show the relay one sender who
        // follows each message with a wrap to the same key: the sender's own.
        for connection in harness.registry.allConnections() {
            let recipients = Set(connection.sentWraps().flatMap(\.recipients))
            #expect(
                !(recipients.contains(account.publicKeyHex) && recipients.count > 1),
                "\(connection.context.rawValue) carries a copy to the account's own key next to a wrap to someone else"
            )
        }
        withExtendedLifetime(transport) {}
    }

    @Test("A gift-wrap pool closes after an idle period with nothing sent, and the next wrap opens a new one")
    @MainActor
    func wrapPoolClosesWhenQuietAndReopensForTheNextWrap() async throws {
        let harness = WrapRelayHarness()
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let wrapContext = TorURLSession.IsolationContext.nostrDM.giftWrapSend
        let idlePeriod = TransportConfig.nostrIdleRelayTeardownSeconds
        let relayCount = harness.manager.defaultRelays.count
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        /// Publishes one wrap and lets every relay accept it. `total` is the
        /// number of wraps each pool has sent by then.
        func publishAndSettle(_ content: String, total: Int) async throws -> NostrEvent {
            let wrap = try NostrProtocol.createPrivateMessage(
                content: content, recipientPubkey: peer.publicKeyHex, senderIdentity: account
            )
            harness.manager.sendEventImmediately(wrap, isolationContext: .nostrDM) { _ in }
            let written = await TestHelpers.waitUntil(
                {
                    let pools = harness.manager.relays.filter { $0.isolationContext == wrapContext }
                    return pools.count == relayCount && pools.allSatisfy { $0.messagesSent == total }
                },
                timeout: TestConstants.settleTimeout
            )
            try #require(written)
            for connection in harness.registry.connections(publishing: wrap.id) {
                try connection.emitOK(eventID: wrap.id, accepted: true)
            }
            let settled = await TestHelpers.waitUntil(
                { harness.manager.confirmedSends.isEmpty },
                timeout: TestConstants.settleTimeout
            )
            try #require(settled)
            return wrap
        }
        /// Fires the idle check of every open wrap pool and waits until each
        /// check either closed its pool or armed the next check.
        func runIdleCheck(expectingOpenPools open: Int) async throws {
            harness.scheduler.runPending(delay: idlePeriod)
            let checked = await TestHelpers.waitUntil(
                {
                    harness.scheduler.pendingCount(delay: idlePeriod) == open
                        && harness.manager.relays.filter { $0.isolationContext == wrapContext }.count == open
                },
                timeout: TestConstants.settleTimeout
            )
            try #require(checked)
        }

        let first = try await publishAndSettle("first", total: 1)
        let firstConnections = harness.registry.connections(publishing: first.id)
        #expect(firstConnections.count == relayCount)

        // The first check after opening never closes the pool.
        try await runIdleCheck(expectingOpenPools: relayCount)
        // A wrap sent since the last check keeps the pool for another period.
        let second = try await publishAndSettle("second", total: 2)
        try await runIdleCheck(expectingOpenPools: relayCount)
        #expect(firstConnections.allSatisfy { $0.cancelCount == 0 })
        #expect(harness.registry.connections(publishing: second.id).allSatisfy { used in
            firstConnections.contains { $0 === used }
        })

        // A whole idle period with nothing sent: the pool closes.
        try await runIdleCheck(expectingOpenPools: 0)
        #expect(firstConnections.allSatisfy { $0.cancelCount >= 1 })
        for relay in harness.manager.defaultRelays {
            #expect(harness.manager.debugActivePoolContexts(for: relay) == [.nostrDM])
        }

        let third = try await publishAndSettle("third", total: 1)
        let reopened = harness.registry.connections(publishing: third.id)
        #expect(reopened.count == relayCount)
        #expect(reopened.allSatisfy { used in !firstConnections.contains { $0 === used } })
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
    }

    @Test("A pool that opened too late for its wrap is still open when the wrap is sent again")
    @MainActor
    func poolThatOpenedTooLateStaysOpenForTheRetry() async throws {
        let harness = WrapRelayHarness(stallsHandshake: { $0 != .nostrDM })
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let relayCount = harness.manager.defaultRelays.count
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        let wrap = try NostrProtocol.createPrivateMessage(
            content: "slow relay", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        let results = OSAllocatedUnfairLock(initialState: [Bool]())
        harness.manager.sendEventImmediately(wrap, isolationContext: .nostrDM) { result in
            results.withLock { $0.append(result) }
        }
        // The relays take longer than the confirmed-send deadline to open the pool.
        harness.scheduler.runPending(delay: TransportConfig.nostrConfirmedSendAckTimeoutSeconds)
        let gaveUp = await TestHelpers.waitUntil(
            { results.withLock { $0 } == [false] },
            timeout: TestConstants.settleTimeout
        )
        try #require(gaveUp)
        let opening = harness.registry.allConnections().filter { $0.context != .nostrDM }
        opening.forEach { $0.completeHandshake() }
        let connected = await TestHelpers.waitUntil(
            {
                let pools = harness.manager.relays.filter { $0.isolationContext.isGiftWrapSend }
                return pools.count == relayCount && pools.allSatisfy(\.isConnected)
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(connected)

        // The idle check finds the pool open and nothing sent. It keeps it:
        // the wrap it opened for comes back.
        let idlePeriod = TransportConfig.nostrIdleRelayTeardownSeconds
        harness.scheduler.runPending(delay: idlePeriod)
        let checked = await TestHelpers.waitUntil(
            { harness.scheduler.pendingCount(delay: idlePeriod) == relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(checked)
        #expect(opening.allSatisfy { $0.cancelCount == 0 })

        harness.manager.sendEventImmediately(wrap, isolationContext: .nostrDM) { result in
            results.withLock { $0.append(result) }
        }
        // The retry goes out at once, on the connections that were opened for it.
        #expect(harness.registry.connections(publishing: wrap.id).count == relayCount)
        #expect(harness.registry.connections(publishing: wrap.id).allSatisfy { used in
            opening.contains { $0 === used }
        })
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
    }

    @Test("A wrap sent while every gift-wrap pool waits out a reconnect backoff retries them at once")
    @MainActor
    func wrapRetriesBackedOffPoolsInsteadOfWaitingOutTheBackoff() async throws {
        let harness = WrapRelayHarness()
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        let first = try NostrProtocol.createPrivateMessage(
            content: "first", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        harness.manager.sendEvent(first, isolationContext: .nostrDM)
        let relayCount = harness.manager.defaultRelays.count
        let opened = await TestHelpers.waitUntil(
            { harness.registry.connections(publishing: first.id).count == relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(opened)

        // Every relay drops the pool. The reconnect timers are held back, as
        // they would be for the length of the backoff.
        let dropped = harness.registry.connections(publishing: first.id)
        dropped.forEach { $0.failReceive(URLError(.networkConnectionLost)) }
        let backedOff = await TestHelpers.waitUntil(
            {
                let pools = harness.manager.relays.filter { $0.isolationContext.isGiftWrapSend }
                return pools.count == relayCount && pools.allSatisfy { $0.reconnectAttempts == 1 }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(backedOff)

        let second = try NostrProtocol.createPrivateMessage(
            content: "second", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        harness.manager.sendEventImmediately(second, isolationContext: .nostrDM) { _ in }
        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(second.id) },
            timeout: TestConstants.settleTimeout
        )
        #expect(published)
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)
    }

    @Test("A location DM wrap goes out while only that location's inbox is connected")
    @MainActor
    func geohashWrapNeedsOnlyItsOwnInbox() async throws {
        let harness = WrapRelayHarness()
        let account = try NostrIdentity.generate()
        let geoIdentity = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let geoContext = TorURLSession.IsolationContext.nostrGeo("9q8yy")
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)
        try await harness.openInbox(for: geoIdentity, id: "dm-geo", context: geoContext)
        let relayCount = harness.manager.defaultRelays.count

        harness.registry.allConnections()
            .filter { $0.context == .nostrDM }
            .forEach { $0.failReceive(URLError(.networkConnectionLost)) }
        let accountIsDown = await TestHelpers.waitUntil(
            { !harness.manager.isDMRelayConnected },
            timeout: TestConstants.settleTimeout
        )
        try #require(accountIsDown)

        // The inbox of one place says nothing about the relays of another.
        let elsewhere = try NostrProtocol.createPrivateMessage(
            content: "elsewhere", recipientPubkey: peer.publicKeyHex, senderIdentity: geoIdentity
        )
        var acceptedElsewhere: Bool?
        harness.manager.sendEventImmediately(elsewhere, isolationContext: .nostrGeo("u4pru")) { acceptedElsewhere = $0 }
        #expect(acceptedElsewhere == false)

        // The first wrap opens the pool. The second one finds it backed off.
        for content in ["first", "second"] {
            let wrap = try NostrProtocol.createPrivateMessage(
                content: content, recipientPubkey: peer.publicKeyHex, senderIdentity: geoIdentity
            )
            var accepted: Bool?
            harness.manager.lastSendTriggeredRecoveryAt = nil
            harness.manager.sendEventImmediately(wrap, isolationContext: geoContext) { accepted = $0 }
            let published = await TestHelpers.waitUntil(
                { harness.registry.connections(publishing: wrap.id).count == relayCount },
                timeout: TestConstants.settleTimeout
            )
            try #require(published)
            let used = harness.registry.connections(publishing: wrap.id)
            #expect(used.allSatisfy { $0.context == geoContext.giftWrapSend })
            try #require(used.first).emitOK(eventID: wrap.id, accepted: true)
            let confirmed = await TestHelpers.waitUntil({ accepted == true }, timeout: TestConstants.settleTimeout)
            #expect(confirmed)

            used.forEach { $0.failReceive(URLError(.networkConnectionLost)) }
            let backedOff = await TestHelpers.waitUntil(
                {
                    let pools = harness.manager.relays.filter { $0.isolationContext == geoContext.giftWrapSend }
                    return pools.count == relayCount && pools.allSatisfy { $0.reconnectAttempts > 0 && !$0.isConnected }
                },
                timeout: TestConstants.settleTimeout
            )
            try #require(backedOff)
        }
        #expect(!harness.manager.isDMRelayConnected)
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: geoIdentity)
    }

    @Test("Leaving a location closes the pool that published its wraps and leaves the account's pool open")
    @MainActor
    func leavingALocationClosesItsWrapPool() async throws {
        let harness = WrapRelayHarness()
        let account = try NostrIdentity.generate()
        let geoIdentity = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let geoContext = TorURLSession.IsolationContext.nostrGeo("9q8yy")
        try await harness.openInbox(for: geoIdentity, id: "dm-geo", context: geoContext)

        let geoWrap = try NostrProtocol.createPrivateMessage(
            content: "geo", recipientPubkey: peer.publicKeyHex, senderIdentity: geoIdentity
        )
        let accountWrap = try NostrProtocol.createPrivateMessage(
            content: "account", recipientPubkey: peer.publicKeyHex, senderIdentity: account
        )
        harness.manager.sendEvent(geoWrap, isolationContext: geoContext)
        harness.manager.sendEvent(accountWrap, isolationContext: .nostrDM)
        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(geoWrap.id) && harness.registry.isPublished(accountWrap.id) },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)

        harness.manager.disconnectIsolationContext(geoContext)

        #expect(harness.registry.connections(publishing: geoWrap.id).allSatisfy { $0.cancelCount >= 1 })
        #expect(harness.registry.connections(publishing: accountWrap.id).allSatisfy { $0.cancelCount == 0 })
    }

    @Test("A gift-wrap context refuses a subscription")
    @MainActor
    func wrapContextRefusesSubscriptions() throws {
        let harness = WrapRelayHarness()
        let account = try NostrIdentity.generate()
        let wrapContext = TorURLSession.IsolationContext.nostrDM.giftWrapSend

        var ended = false
        harness.manager.subscribe(
            filter: .giftWrapsFor(pubkey: account.publicKeyHex),
            id: "misrouted",
            isolationContext: wrapContext,
            handler: { _ in },
            onEOSE: { ended = true }
        )

        #expect(ended)
        #expect(!harness.manager.hasRegisteredSubscription(id: "misrouted"))
        #expect(harness.registry.allConnections().allSatisfy { $0.context != wrapContext })
    }

    @Test("A message also reaches the relays its recipient lists, once a default relay has it")
    @MainActor
    func messageIsCopiedToTheRelaysItsRecipientLists() async throws {
        let harness = WrapRelayHarness()
        let manager = harness.manager
        let account = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        let listed = "wss://inbox.example.com"
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)

        // Wired to the relay manager as `NostrTransport.Dependencies.live` wires it.
        var resolverDependencies = DMRelayListResolver.Dependencies.live(manager: { manager })
        resolverDependencies.isStealth = { false }
        let resolver = DMRelayListResolver(dependencies: resolverDependencies, store: NostrPeerInteropStore())
        let keychain = MockKeychain()
        let peerNoiseKey = Data(repeating: 0x42, count: 32)
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerNoiseKey,
            peerNostrPublicKey: peer.npub,
            peerNickname: "peer",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        let transport = NostrTransport(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [peerNoiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == peerNoiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { account },
                registerPendingGiftWrap: { _ in },
                sendEvent: { manager.sendEvent($0, isolationContext: .nostrDM) },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                sendEventIsolated: { event, context in
                    manager.sendEvent(event, isolationContext: context)
                },
                sendEventImmediatelyIsolated: { event, context, completion in
                    manager.sendEventImmediately(event, isolationContext: context, completion: completion)
                },
                sendToListedRelays: { resolver.deliver($0, toRelaysListedBy: $1) }
            )
        )

        var results: [Bool] = []
        transport.sendPrivateMessageConfirmed("hello", to: PeerID(hexData: peerNoiseKey), messageID: "m-1", timestamp: nil) { accepted, _ in
            results.append(accepted)
        }
        let relayCount = manager.defaultRelays.count
        let messagePublished = await TestHelpers.waitUntil(
            { harness.registry.allConnections().filter { !$0.sentWraps().isEmpty }.count == relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(messagePublished)
        let message = try #require(harness.registry.wraps(to: peer).first)
        // No relay has accepted the message, so nobody was asked for a list.
        let defaultWraps = harness.registry.connections(publishing: message.id)
        #expect(harness.registry.allConnections().allSatisfy { $0.requestedLists().isEmpty })

        try #require(defaultWraps.first).emitOK(eventID: message.id, accepted: true)
        let listRequested = await TestHelpers.waitUntil(
            { harness.registry.allConnections().filter { !$0.requestedLists().isEmpty }.count == relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(listRequested)
        // The message counts as sent before any listed relay is known.
        #expect(results == [true])

        // The lookup names the contact. It runs on connections that carry
        // neither the inbox request nor a wrap.
        let lookups = harness.registry.allConnections().filter { !$0.requestedLists().isEmpty }
        #expect(lookups.allSatisfy { $0.requestedLists() == [peer.publicKeyHex] })
        #expect(lookups.allSatisfy { $0.requestedRecipientKeys().isEmpty && $0.sentEvents().isEmpty })
        #expect(lookups.allSatisfy { $0.context == .dmRelayListLookup })

        let list = try NostrProtocol.createDMRelayListEvent(
            relayURLs: [manager.defaultRelays[0], listed],
            senderIdentity: peer
        )
        for lookup in lookups {
            let id = try #require(lookup.requestIDs().first)
            try lookup.emitEvent(list, subscriptionID: id)
            try lookup.emitEOSE(subscriptionID: id)
        }
        let copied = await TestHelpers.waitUntil(
            { harness.registry.connections(publishing: message.id).count > relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(copied)

        // One copy, for the relay that is not a default relay.
        let copies = harness.registry.connections(publishing: message.id).filter { used in
            !defaultWraps.contains { $0 === used }
        }
        #expect(copies.map(\.url) == [listed])
        #expect(copies.allSatisfy { $0.context == .contactListedGiftWrapSend && $0.requestIDs().isEmpty })
        harness.expectNoWrapOnAConnectionThatAskedForWraps(to: account)

        // A listed relay that refuses the copy changes nothing.
        try #require(copies.first).emitOK(eventID: message.id, accepted: false)
        let refusalRead = await TestHelpers.waitUntil(
            { manager.inFlightFireAndForgetWrites.isEmpty && manager.messageQueue.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(refusalRead)
        #expect(results == [true])
        withExtendedLifetime(transport) {}
    }

    @Test("A copy goes to at most four listed relays, and never again to a default relay")
    @MainActor
    func copyGoesToAtMostFourListedRelays() throws {
        let harness = WrapRelayHarness()
        let wrap = try harness.makeWrap()
        let listed = (1...5).map { "wss://inbox-\($0).example.com" }

        harness.manager.sendGiftWrap(wrap, toContactListedRelays: harness.manager.defaultRelays + listed)

        let used = harness.manager.relays
            .filter { $0.isolationContext == .contactListedGiftWrapSend }
            .map(\.url)
        #expect(Set(used) == Set(listed.prefix(NostrRelayManager.maxContactListedRelays)))
    }

    @Test("Without Tor, a copy goes only to listed relays from the public directory")
    @MainActor
    func withoutTorOnlyDirectoryRelaysGetACopy() async throws {
        let publicRelay = "wss://public.example.com"
        let privateRelay = "wss://private.example.com"
        let harness = WrapRelayHarness(relayDirectory: [publicRelay])
        harness.tor.isOn = false
        let wrap = try harness.makeWrap()

        harness.manager.sendGiftWrap(wrap, toContactListedRelays: [privateRelay, publicRelay])

        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(wrap.id) },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)
        #expect(harness.registry.connections(publishing: wrap.id).map(\.url) == [publicRelay])
        #expect(harness.registry.connectionCount(to: privateRelay) == 0)
    }

    @Test("Turning Tor off stops the reconnect to a listed relay that is not in the public directory")
    @MainActor
    func turningTorOffStopsReconnectToPrivateRelay() async throws {
        let publicRelay = "wss://public.example.com"
        let privateRelay = "wss://private.example.com"
        let harness = WrapRelayHarness(
            relayDirectory: [publicRelay],
            stallsHandshake: { $0 == .contactListedGiftWrapSend }
        )
        harness.manager.sendGiftWrap(try harness.makeWrap(), toContactListedRelays: [privateRelay, publicRelay])
        let opening = [privateRelay, publicRelay].compactMap(harness.registry.connection(to:))
        try #require(opening.count == 2)

        // The relays fail before they get the copy, so it still waits.
        opening.forEach { $0.failReceive(URLError(.networkConnectionLost)) }
        let dropped = await TestHelpers.waitUntil(
            { harness.listedRelays().allSatisfy { $0.reconnectAttempts == 1 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(dropped)
        harness.tor.isOn = false
        harness.scheduler.runAllPending()

        let reconnected = await TestHelpers.waitUntil(
            { harness.registry.connectionCount(to: publicRelay) == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(reconnected)
        #expect(harness.registry.connectionCount(to: privateRelay) == 1)
    }

    @Test("A dead listed relay keeps its backoff and leaves the quick retry to the default relays")
    @MainActor
    func deadListedRelayKeepsItsBackoff() async throws {
        let harness = WrapRelayHarness(stallsHandshake: { $0 == .contactListedGiftWrapSend })
        let account = try NostrIdentity.generate()
        let listed = "wss://inbox.example.com"
        try await harness.openInbox(for: account, id: "chat-messages", context: .nostrDM)
        harness.manager.sendGiftWrap(try harness.makeWrap(), toContactListedRelays: [listed])
        try #require(harness.registry.connection(to: listed)).failReceive(URLError(.networkConnectionLost))
        let backedOff = await TestHelpers.waitUntil(
            { harness.manager.relays.contains { $0.url == listed && $0.reconnectAttempts == 1 } },
            timeout: TestConstants.settleTimeout
        )
        try #require(backedOff)

        harness.manager.sendGiftWrap(try harness.makeWrap(), toContactListedRelays: [listed])

        #expect(harness.registry.connectionCount(to: listed) == 1)
        #expect(harness.manager.lastSendTriggeredRecoveryAt == nil)
    }

    @Test(
        "A disconnected listed relay is retried while a copy waits for it, and then forgotten",
        arguments: [true, false]
    )
    @MainActor
    func listedRelayIsForgottenWhenNoCopyWaits(afterNetworkChange: Bool) async throws {
        let harness = WrapRelayHarness(stallsHandshake: { $0 == .contactListedGiftWrapSend })
        let manager = harness.manager
        let live = "wss://live.example.com"
        let dead = "wss://dead.example.com"
        let wrap = try harness.makeWrap()
        manager.sendGiftWrap(wrap, toContactListedRelays: [live, dead])
        let liveConnection = try #require(harness.registry.connection(to: live))
        liveConnection.completeHandshake()
        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(wrap.id) && manager.inFlightFireAndForgetWrites.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)

        // Both connections fail. Only the dead relay did not get its copy.
        liveConnection.failReceive(URLError(.networkConnectionLost))
        try #require(harness.registry.connection(to: dead)).failReceive(URLError(.networkConnectionLost))
        let liveForgotten = await TestHelpers.waitUntil(
            { harness.listedRelays().map(\.url) == [dead] && harness.listedRelays()[0].reconnectAttempts == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(liveForgotten)
        manager.recoverFailedRelays()
        #expect(harness.registry.connectionCount(to: live) == 1)
        #expect(harness.registry.connectionCount(to: dead) == 2)

        // The copy expires while the relay is down.
        try #require(harness.registry.connection(to: dead)).failReceive(URLError(.networkConnectionLost))
        let failedAgain = await TestHelpers.waitUntil(
            { harness.listedRelays().map(\.reconnectAttempts) == [1] },
            timeout: TestConstants.settleTimeout
        )
        try #require(failedAgain)
        harness.clock.offset = TransportConfig.nostrPendingSendTTLSeconds
        if afterNetworkChange {
            manager.resetForNetworkRecovery()
        } else {
            manager.recoverFailedRelays()
        }

        #expect(harness.listedRelays().isEmpty)
        #expect(harness.registry.connectionCount(to: dead) == 2)
    }

    @Test("A Tor restart does not open a listed relay again when no copy waits for it")
    @MainActor
    func torRestartForgetsAnUnusedListedRelay() async throws {
        let harness = WrapRelayHarness()
        let manager = harness.manager
        let listed = "wss://inbox.example.com"
        let wrap = try harness.makeWrap()
        manager.sendGiftWrap(wrap, toContactListedRelays: [listed])
        let published = await TestHelpers.waitUntil(
            { harness.registry.isPublished(wrap.id) },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)

        manager.handleTorWillRestart()

        #expect(harness.listedRelays().isEmpty)
        #expect(!manager.pendingTorConnectionKeys.contains { $0.context == .contactListedGiftWrapSend })
    }

    @Test("Stealth Mode drops a lookup and a copy that still wait for their connection")
    @MainActor
    func stealthModeDropsWaitingLookupAndCopy() throws {
        let contexts: Set<TorURLSession.IsolationContext> = [.dmRelayListLookup, .contactListedGiftWrapSend]
        let harness = WrapRelayHarness(stallsHandshake: { contexts.contains($0) })
        let manager = harness.manager
        let stealth = WrapRelayHarness.Setting(isOn: false)
        let center = NotificationCenter()
        var dependencies = DMRelayListResolver.Dependencies.live(manager: { manager })
        dependencies.isStealth = { stealth.isOn }
        let resolver = DMRelayListResolver(
            dependencies: dependencies,
            store: NostrPeerInteropStore(),
            notificationCenter: center
        )
        let contact = try NostrIdentity.generate()
        resolver.deliver(try harness.makeWrap(), toRelaysListedBy: contact.publicKeyHex)
        manager.sendGiftWrap(try harness.makeWrap(), toContactListedRelays: ["wss://inbox.example.com"])
        let opening = harness.registry.allConnections().filter { contexts.contains($0.context) }
        try #require(opening.count == manager.defaultRelays.count + 1)
        try #require(manager.messageQueue.count == 1)

        stealth.isOn = true
        center.post(name: PrivacyModeSettings.didChangeNotification, object: nil)

        #expect(manager.messageQueue.isEmpty)
        #expect(!manager.pendingSubscriptions.keys.contains { contexts.contains($0.context) })
        #expect(opening.allSatisfy { $0.cancelCount == 1 })
        // Nothing is left that a network change could open again.
        manager.resetForNetworkRecovery()
        #expect(harness.registry.allConnections().filter { contexts.contains($0.context) }.count == opening.count)
        withExtendedLifetime(resolver) {}
    }

    @Test("Each inbox context has gift-wrap contexts of its own")
    func wrapContextsAreDistinctPerInboxContext() {
        let account = TorURLSession.IsolationContext.nostrDM
        let place = TorURLSession.IsolationContext.nostrGeo("9q8yy")
        // "dm" is a valid two-character geohash.
        let dmGeohash = TorURLSession.IsolationContext.nostrGeo("dm")
        let wrapContexts = [
            account.giftWrapSend, account.ownKeyGiftWrapSend,
            place.giftWrapSend, place.ownKeyGiftWrapSend,
            dmGeohash.giftWrapSend, dmGeohash.ownKeyGiftWrapSend,
            .contactListedGiftWrapSend
        ]

        #expect(Set(wrapContexts + [account, place, dmGeohash]).count == wrapContexts.count + 3)
        for context in wrapContexts {
            #expect(context.isGiftWrapSend)
            // The relay manager applies the rule to whatever context a caller
            // names, so a gift-wrap context must map to itself.
            #expect(context.giftWrapSend == context)
            #expect(context.ownKeyGiftWrapSend == context)
        }
        #expect(![account, place, dmGeohash].contains { $0.isGiftWrapSend })
        #expect(TorURLSession.IsolationContext.nostrCourier.giftWrapSend == .nostrCourier)
        #expect(TorURLSession.IsolationContext.nostrFeed.giftWrapSend == .nostrFeed)
    }
}

// MARK: - Harness

/// A relay manager over mock relay sessions, one per Tor isolation context, so
/// a test can see which connection carried which frame.
@MainActor
private final class WrapRelayHarness {
    /// A setting that the user changes during a test.
    final class Setting {
        var isOn: Bool

        init(isOn: Bool) {
            self.isOn = isOn
        }
    }

    final class Clock {
        var offset: TimeInterval = 0
    }

    let registry: WrapSessionRegistry
    let scheduler: ManualRelayScheduler
    let tor: Setting
    let clock: Clock
    let manager: NostrRelayManager

    init(
        relayDirectory: Set<String> = [],
        stallsHandshake: @escaping @Sendable (TorURLSession.IsolationContext) -> Bool = { _ in false }
    ) {
        let registry = WrapSessionRegistry(stallsHandshake: stallsHandshake)
        let scheduler = ManualRelayScheduler()
        let tor = Setting(isOn: true)
        let clock = Clock()
        self.registry = registry
        self.scheduler = scheduler
        self.tor = tor
        self.clock = clock
        self.manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { tor.isOn },
                hasMutualFavorites: { true },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: Just(Set([Data([0x01])])).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.authorized).eraseToAnyPublisher(),
                torEnforced: { true },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { registry.session(for: .nostrDM) },
                scheduleAfter: { delay, action in scheduler.schedule(delay, action) },
                now: { Date().addingTimeInterval(clock.offset) },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] },
                isInRelayDirectory: { relayDirectory.contains($0) },
                makeSessionForContext: { registry.session(for: $0) }
            )
        )
        // A stalled handshake stays stalled until the test completes it.
        manager.connectPingTimeoutSeconds = 0
    }

    /// The relays the manager knows from contacts' lists.
    func listedRelays() -> [NostrRelayManager.Relay] {
        manager.relays.filter { $0.isolationContext == .contactListedGiftWrapSend }
    }

    func makeWrap() throws -> NostrEvent {
        try NostrProtocol.createPrivateMessage(
            content: "hello",
            recipientPubkey: try NostrIdentity.generate().publicKeyHex,
            senderIdentity: try NostrIdentity.generate()
        )
    }

    /// Subscribes for the wraps addressed to `identity`, as the account inbox
    /// and the location DM inbox do, and waits until every default relay got
    /// the request.
    func openInbox(
        for identity: NostrIdentity,
        id: String,
        context: TorURLSession.IsolationContext
    ) async throws {
        manager.subscribe(
            filter: .giftWrapsFor(pubkey: identity.publicKeyHex),
            id: id,
            isolationContext: context,
            handler: { _ in }
        )
        let relayCount = manager.defaultRelays.count
        let requested = await TestHelpers.waitUntil(
            { [registry, manager] in
                manager.isDMRelayConnected
                    && registry.allConnections()
                        .filter { $0.requestedRecipientKeys().contains(identity.publicKeyHex) }
                        .count == relayCount
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(requested)
    }

    /// The rule under test: a connection that named `identity`'s key in a
    /// subscription publishes no gift wrap.
    func expectNoWrapOnAConnectionThatAskedForWraps(
        to identity: NostrIdentity,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let inboxConnections = registry.allConnections()
            .filter { $0.requestedRecipientKeys().contains(identity.publicKeyHex) }
        #expect(!inboxConnections.isEmpty, sourceLocation: sourceLocation)
        for connection in inboxConnections {
            #expect(
                connection.sentWraps().isEmpty,
                "the \(connection.context.rawValue) connection to \(connection.url) asked for this key's wraps and published a wrap",
                sourceLocation: sourceLocation
            )
        }
    }
}

/// Collects what the relay manager schedules so a test decides when a timer fires.
private final class ManualRelayScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(delay: TimeInterval, action: @Sendable () -> Void)] = []

    func schedule(_ delay: TimeInterval, _ action: @escaping @Sendable () -> Void) {
        lock.withLock { pending.append((delay, action)) }
    }

    func pendingCount(delay: TimeInterval) -> Int {
        lock.withLock { pending.filter { $0.delay == delay }.count }
    }

    func runAllPending() {
        let due = lock.withLock { () -> [@Sendable () -> Void] in
            defer { pending.removeAll() }
            return pending.map(\.action)
        }
        due.forEach { $0() }
    }

    func runPending(delay: TimeInterval) {
        let due = lock.withLock { () -> [@Sendable () -> Void] in
            let due = pending.filter { $0.delay == delay }.map(\.action)
            pending.removeAll { $0.delay == delay }
            return due
        }
        due.forEach { $0() }
    }
}

private final class WrapSessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let stallsHandshake: @Sendable (TorURLSession.IsolationContext) -> Bool
    private var sessions: [TorURLSession.IsolationContext: WrapMockSession] = [:]

    init(stallsHandshake: @escaping @Sendable (TorURLSession.IsolationContext) -> Bool) {
        self.stallsHandshake = stallsHandshake
    }

    func session(for context: TorURLSession.IsolationContext) -> WrapMockSession {
        lock.withLock {
            if let existing = sessions[context] { return existing }
            let created = WrapMockSession(context: context, stallsHandshake: stallsHandshake(context))
            sessions[context] = created
            return created
        }
    }

    func allConnections() -> [WrapMockConnection] {
        lock.withLock { Array(sessions.values) }.flatMap { $0.connections() }
    }

    func connections(publishing eventID: String) -> [WrapMockConnection] {
        allConnections().filter { $0.sentEventIDs().contains(eventID) }
    }

    /// The newest connection to `url`.
    func connection(to url: String) -> WrapMockConnection? {
        allConnections().last { $0.url == url }
    }

    func connectionCount(to url: String) -> Int {
        allConnections().filter { $0.url == url }.count
    }

    func isPublished(_ eventID: String) -> Bool {
        !connections(publishing: eventID).isEmpty
    }

    func wraps(to identity: NostrIdentity) -> [WrapMockConnection.SentEvent] {
        allConnections().flatMap { $0.sentWraps() }.filter { $0.recipients.contains(identity.publicKeyHex) }
    }
}

private final class WrapMockSession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let context: TorURLSession.IsolationContext
    private let stallsHandshake: Bool
    private let lock = NSLock()
    private var opened: [WrapMockConnection] = []

    init(context: TorURLSession.IsolationContext, stallsHandshake: Bool) {
        self.context = context
        self.stallsHandshake = stallsHandshake
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let connection = WrapMockConnection(
                context: context,
                url: url.absoluteString,
                stallsHandshake: stallsHandshake
            )
            opened.append(connection)
            return connection
        }
    }

    func connections() -> [WrapMockConnection] {
        lock.withLock { opened }
    }
}

private final class WrapMockConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    struct SentEvent {
        let id: String
        let kind: Int
        /// The values of the event's `p` tags.
        let recipients: [String]
    }

    let context: TorURLSession.IsolationContext
    let url: String
    private let stallsHandshake: Bool
    private let lock = NSLock()
    private var cancels = 0
    private var sentFrames: [String] = []
    private var stalledPong: (@Sendable (Error?) -> Void)?
    private var receiveHandler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    private var queuedInbound: [Result<URLSessionWebSocketTask.Message, Error>] = []

    init(context: TorURLSession.IsolationContext, url: String, stallsHandshake: Bool) {
        self.context = context
        self.url = url
        self.stallsHandshake = stallsHandshake
    }

    var cancelCount: Int { lock.withLock { cancels } }

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { cancels += 1 }
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            lock.withLock { sentFrames.append(text) }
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
        let stalled = lock.withLock { () -> Bool in
            guard stallsHandshake, stalledPong == nil else { return false }
            stalledPong = pongReceiveHandler
            return true
        }
        if !stalled {
            pongReceiveHandler(nil)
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

    func emitOK(eventID: String, accepted: Bool) throws {
        let data = try JSONSerialization.data(withJSONObject: ["OK", eventID, accepted, ""])
        deliver(.success(.data(data)))
    }

    func emitEvent(_ event: NostrEvent, subscriptionID: String) throws {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event))
        let data = try JSONSerialization.data(withJSONObject: ["EVENT", subscriptionID, encoded])
        deliver(.success(.data(data)))
    }

    func emitEOSE(subscriptionID: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["EOSE", subscriptionID])
        deliver(.success(.data(data)))
    }

    /// The relay drops the connection.
    func failReceive(_ error: Error) {
        deliver(.failure(error))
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

    private func frames() -> [[Any]] {
        lock.withLock { sentFrames }.compactMap { raw in
            guard let data = raw.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [Any]
        }
    }

    func sentEvents() -> [SentEvent] {
        frames().compactMap { frame in
            guard frame.count >= 2,
                  frame[0] as? String == "EVENT",
                  let event = frame[1] as? [String: Any],
                  let id = event["id"] as? String,
                  let kind = event["kind"] as? Int else {
                return nil
            }
            let tags = event["tags"] as? [[String]] ?? []
            return SentEvent(
                id: id,
                kind: kind,
                recipients: tags.filter { $0.count >= 2 && $0[0] == "p" }.map { $0[1] }
            )
        }
    }

    func sentEventIDs() -> [String] {
        sentEvents().map(\.id)
    }

    func sentWraps() -> [SentEvent] {
        sentEvents().filter { $0.kind == NostrProtocol.EventKind.giftWrap.rawValue }
    }

    /// The ids of the subscriptions this connection asked for.
    func requestIDs() -> [String] {
        frames().compactMap { frame in
            guard frame.count >= 2, frame[0] as? String == "REQ" else { return nil }
            return frame[1] as? String
        }
    }

    /// Every key this connection named in a `#p` filter.
    func requestedRecipientKeys() -> Set<String> {
        Set(requestedFilters().flatMap { $0["#p"] as? [String] ?? [] })
    }

    /// Every key whose DM relay list this connection asked for.
    func requestedLists() -> Set<String> {
        Set(requestedFilters()
            .filter { $0["kinds"] as? [Int] == [NostrProtocol.EventKind.dmRelayList.rawValue] }
            .flatMap { $0["authors"] as? [String] ?? [] })
    }

    private func requestedFilters() -> [[String: Any]] {
        frames()
            .filter { $0.count >= 3 && $0[0] as? String == "REQ" }
            .flatMap { $0.dropFirst(2).compactMap { $0 as? [String: Any] } }
    }
}
