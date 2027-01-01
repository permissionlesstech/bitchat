//
// ChatViewModelBootstrapperTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CoreLocation
import Foundation
import os
import Testing
@testable import bitchat

@MainActor
struct ChatViewModelBootstrapperTests {

    /// Nicknames name the authors of messages on screen, including replayed
    /// history from people no longer present. Roster publishes prune presence
    /// state (teleport markers) but must keep those names resolvable for
    /// /msg, /block, autocomplete and DM headers.
    @Test func rosterPublishesKeepNicknamesOfAuthorsWhoAreNotPresent() async {
        let viewModel = makeViewModel()
        // The initial (mesh) channel arrives asynchronously and resets the
        // tracker; let startup settle first.
        await drainMainQueue()

        let geohash = "u4pruyd"
        viewModel.currentGeohash = geohash
        viewModel.participantTracker.setActiveGeohash(geohash)
        let author = String(repeating: "a", count: 64)
        // A replayed message from ten minutes ago: named, but not present.
        viewModel.setGeoNickname("troll", forPubkey: author)
        viewModel.participantTracker.recordParticipant(pubkeyHex: author, seenAt: Date().addingTimeInterval(-600))

        // Someone else arrives, so the roster publishes and the prune runs.
        let newcomer = String(repeating: "b", count: 64)
        viewModel.participantTracker.recordParticipant(pubkeyHex: newcomer)
        await viewModel.participantTracker.pendingRefreshTask?.value
        #expect(viewModel.participantTracker.visiblePeople.map(\.id) == [newcomer])

        #expect(viewModel.geoNicknames[author] == "troll")
    }

    /// Teleport markers follow the roster, which prunes them only as it
    /// changes. A teleport tag replayed from before the activity window must
    /// not mark its absent author: the marker would wait for them, and when
    /// they came back, no longer teleported, they'd still be badged.
    @Test func expiredReplayedTeleportTagDoesNotFollowItsAuthorBackIn() async throws {
        let viewModel = makeViewModel()
        await drainMainQueue()

        let geohash = "u4pruyd"
        viewModel.currentGeohash = geohash
        viewModel.participantTracker.setActiveGeohash(geohash)
        let sender = try NostrIdentity.generate()
        // Replayed on join: a message they sent teleported, ten minutes ago.
        let replayed = try NostrEvent(
            pubkey: sender.publicKeyHex,
            createdAt: Date().addingTimeInterval(-600),
            kind: .ephemeralEvent,
            tags: [["g", geohash], ["t", "teleport"]],
            content: "from earlier"
        ).sign(with: sender.schnorrSigningKey())
        viewModel.nostrCoordinator.inbound.handleNostrEvent(replayed, isHistoryReplay: true)
        await drainMainQueue()

        // They come back, live and local.
        let live = try NostrProtocol.createEphemeralGeohashEvent(
            content: "back",
            geohash: geohash,
            senderIdentity: sender
        )
        viewModel.nostrCoordinator.inbound.handleNostrEvent(live)
        await viewModel.participantTracker.pendingRefreshTask?.value

        let key = sender.publicKeyHex.lowercased()
        #expect(viewModel.participantTracker.visiblePeople.map(\.id) == [key])
        #expect(!viewModel.teleportedGeo.contains(key))
    }

    @Test func teleportedChannelKeepsSelfTeleportBadgeWhenAvailableChannelsAreEmpty() async throws {
        let viewModel = makeViewModel()
        await drainMainQueue()

        let geohash = "u4pru"
        let channel = GeohashChannel(level: .city, geohash: geohash)
        let selfKey = try viewModel.idBridge.deriveIdentity(forGeohash: geohash).publicKeyHex.lowercased()

        #expect(viewModel.locationManager.availableChannels.isEmpty)
        viewModel.locationManager.markTeleported(for: geohash, true)
        viewModel.locationManager.select(.location(channel))
        await drainMainQueue()

        await viewModel.participantTracker.pendingRefreshTask?.value
        #expect(viewModel.locationManager.teleported)
        #expect(viewModel.teleportedGeo.contains(selfKey))
    }

    @Test func switchingChannelsPrunesOnlyDepartedTeleportBadges() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let tracker = viewModel.participantTracker
        let departing = String(repeating: "a", count: 64)
        let arriving = String(repeating: "b", count: 64)
        tracker.setActiveGeohash("u4pru")
        tracker.recordParticipant(pubkeyHex: departing)
        viewModel.nostrCoordinator.presence.markPeerTeleported(departing)
        await tracker.pendingRefreshTask?.value
        #expect(viewModel.teleportedGeo == [departing])

        tracker.setActiveGeohash(nil)
        #expect(viewModel.teleportedGeo.isEmpty)
        tracker.setActiveGeohash("9q8yy")
        tracker.recordParticipant(pubkeyHex: arriving)
        viewModel.nostrCoordinator.presence.markPeerTeleported(arriving)
        await tracker.pendingRefreshTask?.value
        #expect(viewModel.teleportedGeo == [arriving])

        tracker.removeParticipant(pubkeyHex: arriving)
        #expect(viewModel.teleportedGeo.isEmpty)
    }

    @Test func switchingBeforeFirstRosterPublicationRetiresIncomingBadge() async throws {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let tracker = viewModel.participantTracker
        let geohash = "u4pru"
        viewModel.currentGeohash = geohash
        tracker.setActiveGeohash(geohash)
        let sender = try NostrIdentity.generate()
        let arrival = try NostrProtocol.createEphemeralGeohashEvent(
            content: "",
            geohash: geohash,
            senderIdentity: sender,
            teleported: true
        )
        viewModel.nostrCoordinator.inbound.handleNostrEvent(arrival)
        let batch = try #require(tracker.pendingRefreshTask)
        #expect(viewModel.teleportedGeo == [sender.publicKeyHex.lowercased()])
        tracker.setActiveGeohash(nil)
        await batch.value
        #expect(batch.isCancelled)
        #expect(viewModel.teleportedGeo.isEmpty)
        #expect(tracker.visiblePeople.isEmpty)
    }

    // MARK: - Bridge Radio-Copy Tags

    /// A bridged copy is paired with its radio packet by a tag only the
    /// mesh transport can derive. Without this wiring the bridge would
    /// publish copies no receiver can pair. (The tag of a message this
    /// device hears needs no wiring: it comes with the message.)
    @Test func bridgeReadsTheRadioCopyTagOfASentMessageFromTheMeshTransport() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = try makeBridgeWiringHarness()
            defer { harness.cleanup() }
            let tag = "5a619f7ce4b4f3ac3fd57046f0ff44a9"
            harness.stubBLE.radioCopyTagsByMessageID = ["on the radio": tag]

            let askForTagOfSentMessage = try #require(harness.bridge.sentRadioCopyTag)
            let sentTag: String? = await withCheckedContinuation { continuation in
                askForTagOfSentMessage("on the radio") { continuation.resume(returning: $0) }
            }
            #expect(sentTag == tag)
            let tagOfNothing: String? = await withCheckedContinuation { continuation in
                askForTagOfSentMessage("never on the radio") { continuation.resume(returning: $0) }
            }
            #expect(tagOfNothing == nil)
        }
    }

    /// The bridge keeps the tag of a radio message for as long as the
    /// message has a row, and asks the view model whether it has one. A row
    /// counts while it waits in the batch that commits rows to the timeline
    /// and while it is in the timeline, and no longer once it is gone.
    @Test func bridgeAsksTheViewModelWhetherARadioMessageStillHasARow() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = try makeBridgeWiringHarness()
            defer { harness.cleanup() }
            let rowIsPresent = try #require(harness.bridge.isInjectedInboundPresent)
            let heard = BitchatMessage(
                id: "heard on the radio",
                sender: "alice",
                content: "meet at the fountain",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: PeerID(str: "0011223344556677")
            )
            #expect(!rowIsPresent(heard.id))

            harness.viewModel.publicMessagePipeline.enqueue(heard, to: .mesh)
            #expect(rowIsPresent(heard.id))
            #expect(!harness.viewModel.publicConversationContainsMessage(withID: heard.id, in: .mesh))

            harness.viewModel.publicMessagePipeline.flushIfNeeded()
            #expect(harness.viewModel.publicConversationContainsMessage(withID: heard.id, in: .mesh))
            #expect(rowIsPresent(heard.id))

            harness.viewModel.clearPublicConversation(.mesh)
            #expect(!rowIsPresent(heard.id))
        }
    }

    // MARK: - Bridge Rendezvous No-Default-DM-Relay Fallback

    @Test func bridgeRendezvousDoesNotFallBackToDefaultDMRelaysWhenGeoRelaysEmpty() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = try makeBridgeWiringHarness()
            defer { harness.cleanup() }

            harness.closestRelaysBox.withLock { $0 = [:] }
            harness.bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let cellResolved = await TestHelpers.waitUntil { harness.bridge.activeCell != nil }
            try #require(cellResolved)
            await drainMainQueue()

            let builtInURLs = NostrRelayManager.builtInRelayURLs
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.bridge.subscribedCells.isEmpty)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(harness.session.sentPayloads().isEmpty)

            // When GeoRelayDirectory loads and posts `.geoRelayDirectoryDidRefresh`,
            // bridge rendezvous opens strictly on the cell's geo relays.
            let cell = try #require(harness.bridge.activeCell)
            let geoRelay = "wss://geo-bridge-one.example"
            harness.closestRelaysBox.withLock { $0 = [cell: [geoRelay]] }
            harness.notificationCenter.post(name: .geoRelayDirectoryDidRefresh, object: nil)

            let subscribedOnRefresh = await TestHelpers.waitUntil {
                harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && !harness.session.sentPayloads(forURLs: [geoRelay], containing: "REQ").isEmpty
            }
            #expect(subscribedOnRefresh)
            #expect(harness.bridge.subscribedCells.count == 9)
            #expect(harness.bridge.subscribedCells.contains(cell))
            #expect(harness.stubBLE.advertisedCell == cell)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(Set(harness.session.requestedRelayURLs()).subtracting(builtInURLs) == [geoRelay])

            // Subsequent directory refreshes do not tear down or duplicate an active subscription.
            let reqCountBeforeSecondRefresh = harness.session.sentPayloads(containing: "REQ").count
            harness.notificationCenter.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(harness.session.sentPayloads(containing: "REQ").count == reqCountBeforeSecondRefresh)
        }
    }

    @Test func bridgeRendezvousClosesPreviousCellSubscriptionWhenNewCellHasNoGeoRelays() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let harness = try makeBridgeWiringHarness()
            defer { harness.cleanup() }

            let geoRelayA = "wss://geo-cell-a.example"
            let cellA = Geohash.encode(latitude: 55.6761, longitude: 12.5683, precision: BridgeService.Limits.cellPrecision)
            let cellB = Geohash.encode(latitude: 37.7749, longitude: -122.4194, precision: BridgeService.Limits.cellPrecision)
            try #require(cellA != cellB)

            harness.closestRelaysBox.withLock { $0 = [cellA: [geoRelayA]] }
            harness.bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let openedA = await TestHelpers.waitUntil {
                harness.bridge.activeCell == cellA
                    && harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && harness.session.sentPayloads(containing: "\"REQ\"").count == 1
            }
            try #require(openedA)
            #expect(harness.bridge.subscribedCells.contains(cellA))

            // Moving to cell B without geo relays closes cell A and refuses default-relay fallback.
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 37.7749, longitude: -122.4194)]
            )

            let builtInURLs = NostrRelayManager.builtInRelayURLs
            let movedToB = await TestHelpers.waitUntil {
                harness.bridge.activeCell == cellB
                    && !harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && harness.session.sentPayloads(containing: "\"CLOSE\"").count == 1
            }
            #expect(movedToB)
            #expect(harness.bridge.subscribedCells.isEmpty)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(Set(harness.session.requestedRelayURLs()).subtracting(builtInURLs) == [geoRelayA])
        }
    }

    @Test func bridgeRendezvousRetryRespectsActivationStealthAndPanicWipe() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let center = NotificationCenter()
            let suite = "ChatViewModelBootstrapperTests.gates.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }

            let bridge = BridgeService(defaults: defaults, notificationCenter: center)
            let gateway = GatewayService(defaults: defaults)
            let activationAllowed = OSAllocatedUnfairLock(initialState: false)
            let activationSubject = PassthroughSubject<Bool, Never>()
            let harness = try makeBridgeWiringHarness(
                defaults: defaults,
                bridge: bridge,
                gateway: gateway,
                notificationCenter: center,
                activationAllowed: { activationAllowed.withLock { $0 } },
                activationAllowedPublisher: activationSubject.eraseToAnyPublisher()
            )
            defer { harness.cleanup() }

            let cell = Geohash.encode(latitude: 55.6761, longitude: 12.5683, precision: BridgeService.Limits.cellPrecision)
            let geoRelay = "wss://geo-gated.example"
            harness.closestRelaysBox.withLock { $0 = [cell: [geoRelay]] }
            bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let resolved = await TestHelpers.waitUntil { bridge.activeCell == cell }
            try #require(resolved)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(bridge.subscribedCells.isEmpty)

            // Directory refresh while network activation is closed must NOT subscribe.
            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.requestedRelayURLs().isEmpty)

            // Opening activation gate retries and subscribes strictly on geoRelay.
            activationAllowed.withLock { $0 = true }
            activationSubject.send(true)
            let openedOnActivation = await TestHelpers.waitUntil {
                harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && harness.session.requestedRelayURLs() == [geoRelay]
            }
            #expect(openedOnActivation)

            // Switching to Stealth disables bridge and keeps refreshes quiet.
            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
            await drainMainQueue()
            #expect(!bridge.isEnabled)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

            // Restoring Everyday enables bridge; panicRecoveryBlocked still gates retries while bridge is enabled.
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
            await drainMainQueue()
            #expect(bridge.isEnabled)

            harness.relayManager.unsubscribe(id: "bridge-rendezvous")
            let reqCountBeforeBlocked = harness.session.sentPayloads(containing: "REQ").count
            harness.viewModel.setPanicRecoveryBlocked(true)
            activationSubject.send(false)
            activationSubject.send(true)
            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.sentPayloads(containing: "REQ").count == reqCountBeforeBlocked)

            // Panic wipe + blocked recovery clear bridge and ignore fresh activation transitions and refreshes.
            bridge.resetForPanic()
            #expect(!bridge.isEnabled)
            #expect(bridge.activeCell == nil)
            #expect(harness.stubBLE.advertisedCell == nil)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

            center.post(name: .geoRelayDirectoryDidRefresh, object: nil)
            activationSubject.send(false)
            activationSubject.send(true)
            await drainMainQueue()
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.requestedRelayURLs() == [geoRelay])
            #expect(harness.session.sentPayloads(containing: "REQ").count == reqCountBeforeBlocked)
        }
    }

    @Test func bridgeRendezvousUsesLiveGeoRelayDirectoryAndRetriesAfterRefresh() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let directoryRelays = ["wss://geo-live-dir.example"]
            let mockEntry = GeoRelayDirectory.Entry(host: "geo-live-dir.example", lat: 55.6761, lon: 12.5683)
            let center = NotificationCenter()
            let dirSuite = "ChatViewModelBootstrapperTests.dir.\(UUID().uuidString)"
            let dirDefaults = try #require(UserDefaults(suiteName: dirSuite))
            dirDefaults.removePersistentDomain(forName: dirSuite)
            defer { dirDefaults.removePersistentDomain(forName: dirSuite) }

            let dirDeps = GeoRelayDirectoryDependencies(
                userDefaults: dirDefaults,
                notificationCenter: center,
                now: Date.init,
                remoteURL: URL(string: "https://example.com/relays.csv")!,
                fetchInterval: 3600,
                refreshCheckInterval: 3600,
                retryInitialSeconds: 60,
                retryMaxSeconds: 600,
                awaitTorReady: { true },
                makeFetchData: {
                    let csv = "Relay URL,Latitude,Longitude\ngeo-live-dir.example,\(mockEntry.lat),\(mockEntry.lon)\n"
                    return { _ in Data(csv.utf8) }
                },
                readData: { _ in nil },
                writeData: { _, _ in },
                cacheURL: { nil },
                bundledCSVURLs: { [] },
                currentDirectoryPath: { nil },
                retrySleep: { _ in },
                activeNotificationName: nil,
                autoStart: false,
                validationPolicy: GeoRelayDirectoryValidationPolicy(
                    maximumBytes: 64 * 1024,
                    maximumRows: 100,
                    maximumEntries: 100,
                    minimumRemoteEntries: 1,
                    minimumRetainedFraction: 0.0
                ),
                isNetworkActivationAllowed: { true }
            )
            let directory = GeoRelayDirectory(dependencies: dirDeps, asyncLocalLoad: false)
            #expect(directory.entries.isEmpty)

            let harness = try makeBridgeWiringHarness(
                notificationCenter: center,
                closestRelays: { geohash, count in directory.closestRelays(toGeohash: geohash, count: count) }
            )
            defer { harness.cleanup() }

            harness.bridge.setEnabled(true)
            harness.locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
            )

            let builtInURLs = NostrRelayManager.builtInRelayURLs
            let cellResolved = await TestHelpers.waitUntil { harness.bridge.activeCell != nil }
            try #require(cellResolved)
            #expect(!harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(harness.session.sentPayloads().isEmpty)

            directory.prefetchIfNeeded(force: true)

            let subscribedFromDirectory = await TestHelpers.waitUntil {
                harness.relayManager.hasRegisteredSubscription(id: "bridge-rendezvous")
                    && !harness.session.sentPayloads(forURLs: Set(directoryRelays), containing: "REQ").isEmpty
            }
            #expect(subscribedFromDirectory)
            #expect(harness.session.sentPayloads(forURLs: builtInURLs).isEmpty)
            #expect(Set(harness.session.requestedRelayURLs()).subtracting(builtInURLs) == Set(directoryRelays))
        }
    }

    // MARK: - Bridge messages that wait for a relay

    enum StepBeforeReconnect: CaseIterable {
        case bridgeStaysOn, stealthMode, bridgeSwitchedOff
    }

    @Test(arguments: StepBeforeReconnect.allCases)
    func waitingBridgeMessageIsSentOnlyIfTheBridgeStaysOn(_ step: StepBeforeReconnect) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let center = NotificationCenter()
            let harness = try makeBridgeWiringHarness(notificationCenter: center)
            defer { harness.cleanup() }
            _ = try await openBridgeWhileCellRelayIsDown(harness)

            let content = "typed before the switch"
            harness.bridge.bridgeOutgoing(
                content: content,
                senderPeerID: PeerID(str: "0011223344556677"),
                timestamp: Date()
            )
            // The copy goes to the relays once the mesh transport has given
            // its radio-copy tag, which takes a turn of the main actor.
            let queued = await TestHelpers.waitUntil { harness.relayManager.debugPendingMessageQueueCount == 1 }
            #expect(queued)

            switch step {
            case .bridgeStaysOn: break
            case .stealthMode: PrivacyModeSettings.setMode(.stealth, in: harness.defaults, notificationCenter: center)
            case .bridgeSwitchedOff: harness.bridge.setEnabled(false)
            }
            await drainMainQueue()
            let staysOn = step == .bridgeStaysOn
            #expect(harness.bridge.isEnabled == staysOn)
            #expect(harness.relayManager.debugPendingMessageQueueCount == (staysOn ? 1 : 0))

            harness.session.setUnreachable([])
            harness.relayManager.resetForNetworkRecovery()
            let sent = await TestHelpers.waitUntil(
                { !harness.session.sentPayloads(containing: content).isEmpty },
                timeout: staysOn ? TestConstants.settleTimeout : TestConstants.negativeWaitWindow
            )
            #expect(sent == staysOn)
        }
    }

    /// Stealth Mode allows location channels, so a message that waits for one
    /// must stay. A bridge event carried for a mesh peer must go.
    @Test func stealthDropsCarriedBridgeEventsAndKeepsLocationChannelMessages() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let center = NotificationCenter()
            let harness = try makeBridgeWiringHarness(notificationCenter: center)
            defer { harness.cleanup() }
            let cell = try await openBridgeWhileCellRelayIsDown(harness)

            let peer = try NostrIdentity.generate()
            let carried = try NostrProtocol.createBridgeMeshEvent(content: "from a peer", cell: cell, senderIdentity: peer)
            harness.bridge.publishToRelays?(carried, cell, false)
            let channelMessage = try NostrProtocol.createEphemeralGeohashEvent(
                content: "to a location channel",
                geohash: cell,
                senderIdentity: peer
            )
            harness.relayManager.sendEvent(channelMessage, to: [Self.cellRelay])
            #expect(harness.relayManager.messageQueue.map(\.event.id) == [carried.id, channelMessage.id])

            PrivacyModeSettings.setMode(.stealth, in: harness.defaults, notificationCenter: center)
            await drainMainQueue()
            #expect(harness.relayManager.messageQueue.map(\.event.id) == [channelMessage.id])
        }
    }

    private nonisolated static let cellRelay = "wss://geo-bridge-queue.example"

    /// Opens the bridge in a cell whose only relay is down. Other relays are up.
    private func openBridgeWhileCellRelayIsDown(_ harness: BridgeWiringHarness) async throws -> String {
        let cell = Geohash.encode(latitude: 55.6761, longitude: 12.5683, precision: BridgeService.Limits.cellPrecision)
        harness.session.setUnreachable([Self.cellRelay])
        harness.closestRelaysBox.withLock { $0 = [cell: [Self.cellRelay]] }
        harness.bridge.setEnabled(true)
        harness.locationManager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 55.6761, longitude: 12.5683)]
        )
        let settled = await TestHelpers.waitUntil {
            harness.bridge.activeCell == cell
                && harness.relayManager.isConnected
                && harness.relayManager.getRelayStatuses().contains { $0.url == Self.cellRelay && $0.reconnectAttempts > 0 }
        }
        try #require(settled)
        return cell
    }

    @Test("markLocallyParticipated notifies @Observable observers without relying on groups self-assignment")
    func groupLocalParticipationNotifiesObserversWithoutMutatingGroupsArray() async {
        let viewModel = makeViewModel()
        let groupID = Data(repeating: 0x31, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x42, count: BitchatGroup.keyLength)
        let creator = GroupMember(
            fingerprint: String(repeating: "aa", count: 32),
            signingKey: Data(repeating: 0x11, count: 32),
            nickname: "creator"
        )
        let localMember = GroupMember(
            fingerprint: String(repeating: "bb", count: 32),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: "me"
        )
        let group = BitchatGroup(
            groupID: groupID,
            name: "Unsolicited Crew",
            epoch: 1,
            members: [creator, localMember],
            creatorFingerprint: creator.fingerprint
        )
        #expect(viewModel.groupStore.upsert(group, key: key, isUnsolicitedInvite: true))
        await drainMainQueue()
        #expect(!viewModel.groupStore.isLocallyParticipated(groupID: groupID))
        #expect(!viewModel.shouldActivateHybridNostr(forRoutes: [:]))

        var notifications = 0
        let token = ObservationToken.observe {
            _ = viewModel.groupStore.groups
            _ = viewModel.groupStore.locallyParticipatedGroupIDs
        } onChange: {
            notifications += 1
        }
        defer { token.cancel() }

        viewModel.groupStore.markLocallyParticipated(groupID: groupID)
        let notified = await TestHelpers.waitUntil { notifications == 1 }
        #expect(notified)
        #expect(viewModel.groupStore.isLocallyParticipated(groupID: groupID))
        #expect(viewModel.shouldActivateHybridNostr(forRoutes: [:]))
    }

    @Test("Unsolicited Crew group invite cannot authorize inbound UWB ranging until local participation")
    func unsolicitedCrewGroupDoesNotAuthorizeUWBRanging() async throws {
        let viewModel = makeViewModel()
        let mockTransport = try #require(viewModel.meshService as? MockTransport)
        let groupID = Data(repeating: 0x77, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x88, count: BitchatGroup.keyLength)
        let strangerNoiseKey = Data(repeating: 0x99, count: 32)
        let strangerFP = strangerNoiseKey.sha256Fingerprint()
        let strangerPeerID = PeerID(str: String(strangerFP.prefix(16)))
        mockTransport.peerFingerprints[strangerPeerID] = strangerFP

        let stranger = GroupMember(
            fingerprint: strangerFP,
            signingKey: Data(repeating: 0x12, count: 32),
            nickname: "stranger"
        )
        let localMember = GroupMember(
            fingerprint: String(repeating: "ff", count: 32),
            signingKey: Data(repeating: 0x23, count: 32),
            nickname: "me"
        )
        let unsolicitedCrew = BitchatGroup(
            groupID: groupID,
            name: "Unsolicited Crew",
            epoch: 1,
            members: [stranger, localMember],
            creatorFingerprint: stranger.fingerprint,
            crewModeEnabled: true
        )
        #expect(viewModel.groupStore.upsert(unsolicitedCrew, key: key, isUnsolicitedInvite: true))
        #expect(viewModel.getFingerprint(for: strangerPeerID) == strangerFP)

        // Unsolicited Crew invite must fail closed for inbound UWB ranging.
        #expect(!ChatViewModelBootstrapper.isPeerAuthorizedForCrewRanging(strangerPeerID, groupID: groupID, in: viewModel))

        // After explicit local participation, Crew UWB ranging is authorized for members.
        viewModel.groupStore.markLocallyParticipated(groupID: groupID)
        #expect(ChatViewModelBootstrapper.isPeerAuthorizedForCrewRanging(strangerPeerID, groupID: groupID, in: viewModel))
    }

    @Test("recordVerifiedMemberNostrPubkey notifies @Observable observers even when unverified member key already matches")
    func verifiedMemberBindingNotifiesObserversWhenGroupsArrayIsEqual() async {
        let viewModel = makeViewModel()
        let groupID = Data(repeating: 0x51, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x62, count: BitchatGroup.keyLength)
        let memberNostrHex = String(repeating: "cd", count: 32)
        let creator = GroupMember(
            fingerprint: String(repeating: "cc", count: 32),
            signingKey: Data(repeating: 0x33, count: 32),
            nickname: "creator"
        )
        let member = GroupMember(
            fingerprint: String(repeating: "dd", count: 32),
            signingKey: Data(repeating: 0x44, count: 32),
            nickname: "bob",
            nostrPubkeyHex: memberNostrHex
        )
        let group = BitchatGroup(
            groupID: groupID,
            name: "Verified Route Group",
            epoch: 1,
            members: [creator, member],
            creatorFingerprint: creator.fingerprint
        )
        #expect(viewModel.groupStore.upsert(group, key: key))
        await drainMainQueue()
        #expect(viewModel.groupStore.verifiedMemberNostrPubkeyHex(inGroup: groupID, member: member) == nil)

        var notifications = 0
        let token = ObservationToken.observe {
            _ = viewModel.groupStore.groups
            _ = viewModel.groupStore.verifiedMemberBindingsByGroupID
        } onChange: {
            notifications += 1
        }
        defer { token.cancel() }

        #expect(
            viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: groupID,
                memberFingerprint: member.fingerprint,
                signingKey: member.signingKey,
                nostrPubkeyHex: memberNostrHex
            )
        )
        let notified = await TestHelpers.waitUntil { notifications == 1 }
        #expect(notified)
        #expect(viewModel.groupStore.verifiedMemberNostrPubkeyHex(inGroup: groupID, member: member) == memberNostrHex)
    }

    private struct BridgeWiringHarness {
        let viewModel: ChatViewModel
        let stubBLE: StubMeshBridgingTransport
        let bridge: BridgeService
        let gateway: GatewayService
        let relayManager: NostrRelayManager
        let locationManager: LocationChannelManager
        let session: RecordingBridgeRelaySession
        let notificationCenter: NotificationCenter
        let defaults: UserDefaults
        let defaultsSuite: String
        let closestRelaysBox: OSAllocatedUnfairLock<[String: [String]]>

        @MainActor
        func cleanup() {
            viewModel.cancellables.removeAll()
            viewModel.observations.removeAll()
            viewModel.endGeohashSampling()
            relayManager.resetForPanicWipe()
            bridge.resetForPanic()
            gateway.resetForPanic()
            defaults.removePersistentDomain(forName: defaultsSuite)
        }
    }

    private func makeBridgeWiringHarness(
        defaults existingDefaults: UserDefaults? = nil,
        bridge existingBridge: BridgeService? = nil,
        gateway existingGateway: GatewayService? = nil,
        notificationCenter: NotificationCenter = NotificationCenter(),
        activationAllowed: @escaping @Sendable () -> Bool = { true },
        activationAllowedPublisher: AnyPublisher<Bool, Never> = Empty<Bool, Never>().eraseToAnyPublisher(),
        closestRelays customClosestRelays: (@MainActor (String, Int) -> [String])? = nil
    ) throws -> BridgeWiringHarness {
        let suite = "ChatViewModelBootstrapperTests.bridge.\(UUID().uuidString)"
        let defaults = try existingDefaults ?? #require(UserDefaults(suiteName: suite))
        if existingDefaults == nil {
            defaults.removePersistentDomain(forName: suite)
        }

        let locationManager = LocationChannelManager(
            storage: defaults,
            locationManager: BootstrapperStubLocationManaging(authorizationStatus: .authorizedAlways),
            geocoder: BootstrapperStubGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let keychain = MockKeychain()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: locationManager,
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        viewModel.geoChannelCoordinator = nil
        viewModel.endGeohashSampling()

        let bootstrapper = ChatViewModelBootstrapper(viewModel: viewModel)
        let stubBLE = StubMeshBridgingTransport()
        let bridge = existingBridge ?? BridgeService(defaults: defaults, notificationCenter: notificationCenter)
        let gateway = existingGateway ?? GatewayService(defaults: defaults)
        let session = RecordingBridgeRelaySession()
        let relayManager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: activationAllowed,
                userTorEnabled: { false },
                hasMutualFavorites: { false },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: Just(Set<Data>()).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.authorized).eraseToAnyPublisher(),
                torEnforced: { false },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { session },
                scheduleAfter: { _, _ in },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] }
            )
        )
        viewModel.nostrRelayManager = relayManager

        let closestRelaysBox = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])
        let closestRelaysLookup = customClosestRelays ?? { geohash, count in
            Array((closestRelaysBox.withLock { $0[geohash] } ?? []).prefix(count))
        }
        bootstrapper.configureBridge(
            bleService: stubBLE,
            bridge: bridge,
            gateway: gateway,
            relayManager: relayManager,
            closestRelays: closestRelaysLookup,
            notificationCenter: notificationCenter,
            activationAllowedPublisher: activationAllowedPublisher
        )
        return BridgeWiringHarness(
            viewModel: viewModel,
            stubBLE: stubBLE,
            bridge: bridge,
            gateway: gateway,
            relayManager: relayManager,
            locationManager: locationManager,
            session: session,
            notificationCenter: notificationCenter,
            defaults: defaults,
            defaultsSuite: suite,
            closestRelaysBox: closestRelaysBox
        )
    }

    /// A private location manager: the shared one is switched by other
    /// suites running in parallel, and a switch clears nicknames and
    /// teleport markers.
    private func makeViewModel() -> ChatViewModel {
        let keychain = MockKeychain()
        let locationSuite = "ChatViewModelBootstrapperTests.\(UUID().uuidString)"
        let locationStorage = UserDefaults(suiteName: locationSuite) ?? .standard
        locationStorage.removePersistentDomain(forName: locationSuite)
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: locationStorage),
            userDefaults: locationStorage,
            panicMediaWipe: {}
        )
    }

    @MainActor
    private func drainMainQueue() async {
        for _ in 0..<4 {
            await TestHelpers.waitForMainQueueTurn()
        }
    }
}

private final class StubMeshBridgingTransport: MeshBridgingTransport {
    private(set) var advertisedCell: String?
    var radioCopyTagsByMessageID: [String: String] = [:]
    var onNostrCarrierPacket: (@MainActor (Data, PeerID, Bool) -> Void)?
    var onVerifiedPeerAnnounce: (@Sendable (PeerID) -> Void)?

    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {}
    func setLocalBridgeGeohash(_ cell: String?) { advertisedCell = cell }
    func advertisedBridgeGeohash() -> String? { nil }
    func reachableGatewayPeers() -> [PeerID] { [] }
    func reachableBridgePeers() -> [PeerID] { [] }
    func sendNostrCarrier(_ payload: Data, to gatewayPeer: PeerID) -> Bool { false }
    func broadcastNostrCarrier(_ payload: Data) {}
    func radioCopyTag(
        forSentPublicMessageID messageID: String,
        completion: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        let tag = radioCopyTagsByMessageID[messageID]
        Task { @MainActor in completion(tag) }
    }
    func sealBridgeCourierEnvelope(_ content: String, messageID: String, recipientNoiseKey: Data) -> CourierEnvelope? { nil }
    func openBridgedCourierEnvelope(_ envelope: CourierEnvelope) -> Bool { false }
    func deliverBridgedEnvelope(_ envelope: CourierEnvelope, to peerID: PeerID) -> Bool { false }
    func verifiedPeersWithNoiseKeys() -> [(peerID: PeerID, noiseKey: Data)] { [] }
}

private final class RecordingBridgeRelaySession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var connectionsByURL: [String: [RecordingBridgeRelayConnection]] = [:]
    private var unreachableURLs: Set<String> = []

    /// New connections to these relays fail their first ping.
    func setUnreachable(_ urls: Set<String>) {
        lock.withLock { unreachableURLs = urls }
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let isUnreachable = unreachableURLs.contains(url.absoluteString)
            let conn = RecordingBridgeRelayConnection(pingError: isUnreachable ? NSError(domain: "ping", code: 1) : nil)
            connectionsByURL[url.absoluteString, default: []].append(conn)
            return conn
        }
    }

    func requestedRelayURLs() -> [String] {
        lock.withLock { Array(connectionsByURL.keys) }
    }

    func sentPayloads(forURLs urls: Set<String>? = nil, containing substring: String? = nil) -> [String] {
        let all: [String] = lock.withLock {
            let selected: [RecordingBridgeRelayConnection] = if let urls {
                urls.flatMap { connectionsByURL[$0] ?? [] }
            } else {
                connectionsByURL.values.flatMap { $0 }
            }
            return selected.flatMap { $0.sentStrings() }
        }
        guard let substring else { return all }
        return all.filter { $0.contains(substring) }
    }
}

private final class RecordingBridgeRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var strings: [String] = []
    private let pingError: NSError?

    init(pingError: NSError?) {
        self.pingError = pingError
    }

    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            lock.withLock { strings.append(text) }
        }
        completionHandler(nil)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {}
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        pongReceiveHandler(pingError)
    }

    func sentStrings() -> [String] {
        lock.withLock { strings }
    }
}

private final class BootstrapperStubLocationManaging: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus

    init(authorizationStatus: CLAuthorizationStatus) {
        self.authorizationStatus = authorizationStatus
    }

    func requestWhenInUseAuthorization() {}
    func requestLocation() {}
    func startUpdatingLocation() {}
    func stopUpdatingLocation() {}
}

private final class BootstrapperStubGeocoder: LocationStateGeocoding {
    func cancelGeocode() {}
    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void
    ) {
        completionHandler(nil, nil)
    }
}
