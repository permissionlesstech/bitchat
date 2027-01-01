//
// BridgeServiceTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("Mesh bridge policy")
@MainActor
struct BridgeServiceTests {
    nonisolated private static let cell = "u4pruy"

    /// Closure-injected harness around `BridgeService` recording every side
    /// effect, with a controllable clock, location, and connectivity.
    @MainActor
    private final class Fixture {
        private final class ClockBox {
            var now = Date()
        }

        var relaysConnected = true
        var locationCell: String? = BridgeServiceTests.cell
        var meshAdvertisedCell: String?
        var bridgePeers: [PeerID] = []
        var sendSucceeds = true
        var locallySeenMessageIDs: Set<String> = []
        /// Mesh message ID -> the tag of the radio packet that carried it,
        /// as the transport answers for a message this device sent.
        var radioCopyTags: [String: String] = [:]
        var injectedPresenceOverride: ((String) -> Bool)?
        var nickname = "tester"
        /// The mesh timeline next to the bridge. The real store: rows sit in
        /// timestamp order, and the oldest timestamp goes first at the cap.
        let meshTimeline = ConversationStore()
        /// Radio rows the app has taken and not committed yet (its UI batch).
        private(set) var rowsWaitingForTheTimeline: [BitchatMessage] = []

        private(set) var published: [(event: NostrEvent, cell: String)] = []
        /// Event ID -> the `fromOwnLocation` flag it was published with.
        private(set) var publishedFromOwnLocation: [String: Bool] = [:]

        /// Published chat messages only — the fixture's own presence
        /// heartbeats (kind 20001, sent on enable) are filtered out.
        var publishedMessages: [(event: NostrEvent, cell: String)] {
            published.filter { $0.event.kind == NostrProtocol.EventKind.ephemeralEvent.rawValue }
        }
        private(set) var broadcasts: [Data] = []
        private(set) var injected: [BridgeService.InboundBridgeMessage] = []
        private(set) var removedInjectedMessageIDs: [String] = []
        private(set) var uplinkSends: [(payload: Data, peer: PeerID)] = []
        private(set) var openedSubscriptions: [[String]] = []
        private(set) var closedSubscriptions = 0
        private(set) var enabledChanges: [Bool] = []
        private(set) var locationFixRequests = 0
        private(set) var cellChanges: [String?] = []
        private(set) var scheduledTimers: [(delay: TimeInterval, work: @MainActor () -> Void)] = []

        private let clock = ClockBox()
        let identity: NostrIdentity
        let defaults: UserDefaults
        let service: BridgeService

        init(
            enabled: Bool = true,
            notificationCenter: NotificationCenter = .default,
            verifyEventSignature: @escaping (NostrEvent) -> Bool = { $0.isValidSignature() }
        ) {
            let suite = "BridgeServiceTests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            guard let generatedIdentity = try? NostrIdentity.generate() else {
                preconditionFailure("Failed to generate NostrIdentity in BridgeServiceTests harness")
            }
            identity = generatedIdentity
            let clock = clock
            service = BridgeService(
                defaults: defaults,
                now: { clock.now },
                verifyEventSignature: verifyEventSignature,
                notificationCenter: notificationCenter
            )
            service.publishToRelays = { [weak self] event, cell, fromOwnLocation in
                self?.published.append((event, cell))
                self?.publishedFromOwnLocation[event.id] = fromOwnLocation
            }
            service.openSubscription = { [weak self] cells in
                self?.openedSubscriptions.append(cells)
            }
            service.closeSubscription = { [weak self] in
                self?.closedSubscriptions += 1
            }
            service.relaysConnected = { [weak self] in self?.relaysConnected ?? false }
            service.locationCell = { [weak self] in self?.locationCell }
            service.requestLocationFix = { [weak self] in self?.locationFixRequests += 1 }
            service.meshAdvertisedCell = { [weak self] in self?.meshAdvertisedCell }
            service.sendToBridgePeer = { [weak self] payload, peer in
                guard let self, self.sendSucceeds else { return false }
                self.uplinkSends.append((payload, peer))
                return true
            }
            service.availableBridgePeers = { [weak self] in self?.bridgePeers ?? [] }
            service.broadcastToMesh = { [weak self] payload in
                self?.broadcasts.append(payload)
            }
            service.injectInbound = { [weak self] message in
                self?.injected.append(message)
            }
            service.removeInjectedInbound = { [weak self] messageID in
                self?.removedInjectedMessageIDs.append(messageID)
            }
            service.isInjectedInboundPresent = { [weak self] messageID in
                guard let self else { return false }
                return self.injectedPresenceOverride?(messageID)
                    ?? (self.injected.contains { $0.messageID == messageID }
                        || self.rowsWaitingForTheTimeline.contains { $0.id == messageID }
                        || self.meshTimelineHolds(messageID))
            }
            service.isMessageSeenLocally = { [weak self] id in
                guard let self else { return false }
                return self.locallySeenMessageIDs.contains(id) || self.meshTimelineHolds(id)
            }
            service.sentRadioCopyTag = { [weak self] id, completion in
                completion(self?.radioCopyTags[id])
            }
            service.deriveIdentity = { [weak self] _ in
                guard let self else { throw NostrError.invalidEvent }
                return self.identity
            }
            service.myNickname = { [weak self] in self?.nickname ?? "" }
            service.onEnabledChanged = { [weak self] enabled in self?.enabledChanges.append(enabled) }
            service.onActiveCellChanged = { [weak self] cell in self?.cellChanges.append(cell) }
            service.scheduleTimer = { [weak self] delay, work in
                self?.scheduledTimers.append((delay, work))
            }
            if enabled {
                service.setEnabled(true)
            }
        }

        func advance(_ seconds: TimeInterval) {
            clock.now = clock.now.addingTimeInterval(seconds)
        }

        func fireScheduledTimers() {
            let due = scheduledTimers
            scheduledTimers.removeAll()
            for item in due { item.work() }
        }

        private func meshTimelineHolds(_ messageID: String) -> Bool {
            meshTimeline.conversationsByID[.mesh]?.containsMessage(withID: messageID) ?? false
        }

        /// What became of a public message heard over the radio.
        enum RadioRow {
            /// Committed to the timeline.
            case shown
            /// Taken by the app and still in its UI batch.
            case waiting
            /// Hidden by the app: a blocked sender, the rate limit.
            case hidden
        }

        /// A public message arrives over the radio, in the order the app
        /// handles it: the bridge is told first, with the tag of the packet,
        /// and then the app decides about the row. A sender can put one
        /// message into several packets; each `packet` is signed anew.
        @discardableResult
        func hearOnRadio(
            _ content: String,
            sentAt: Date,
            packet: Int = 0,
            row: RadioRow = .shown
        ) throws -> (messageID: String, tag: String) {
            let messageID = MeshMessageIdentity.stableID(
                senderIDHex: BridgeServiceTests.remoteMeshSenderID,
                timestampMs: MeshMessageIdentity.millisecondTimestamp(sentAt),
                content: content
            )
            let signature = Data("signature \(packet) of \(content)".utf8)
            let tag = try #require(MeshMessageIdentity.radioCopyTag(signature: signature))
            service.handleAuthenticatedRadioMessage(messageID: messageID, radioCopyTag: tag)
            let message = BitchatMessage(
                id: messageID,
                sender: "remote",
                content: content,
                timestamp: sentAt,
                isRelay: false,
                senderPeerID: PeerID(str: BridgeServiceTests.remoteMeshSenderID)
            )
            switch row {
            case .shown: meshTimeline.append(message, to: .mesh)
            case .waiting: rowsWaitingForTheTimeline.append(message)
            case .hidden: break
            }
            return (messageID, tag)
        }

        /// The app's UI batch runs: the waiting rows go to the timeline.
        func commitWaitingRows() {
            let rows = rowsWaitingForTheTimeline
            rowsWaitingForTheTimeline.removeAll()
            for row in rows { meshTimeline.append(row, to: .mesh) }
        }
    }

    // MARK: Event helpers

    nonisolated private static let remoteMeshSenderID = "feedfacecafef00d"
    nonisolated private static let remoteMeshTimestampMs: UInt64 = 1_750_000_000_000

    /// A bridged copy as earlier releases and Android publish it: the `m`
    /// tag names the mesh sender and the wire timestamp. Receivers must keep
    /// reading it.
    private func makeRemoteEvent(
        cell: String = BridgeServiceTests.cell,
        content: String = "hi \(UUID().uuidString.prefix(8))",
        meshSenderID: String = BridgeServiceTests.remoteMeshSenderID,
        meshTimestampMs: UInt64 = BridgeServiceTests.remoteMeshTimestampMs,
        identity: NostrIdentity? = nil
    ) throws -> NostrEvent {
        let signer = try identity ?? NostrIdentity.generate()
        return try NostrEvent(
            pubkey: signer.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: [
                ["r", cell],
                ["n", "remote"],
                [
                    "m",
                    stableID(content: content, meshSenderID: meshSenderID, meshTimestampMs: meshTimestampMs),
                    meshSenderID,
                    String(meshTimestampMs)
                ]
            ],
            content: content
        ).sign(with: signer.schnorrSigningKey())
    }

    /// A bridged copy as this version publishes it: the `m` tag is the tag
    /// of the radio packet and names no device.
    private func makeTaggedEvent(
        content: String,
        radioCopyTag: String,
        identity: NostrIdentity? = nil
    ) throws -> NostrEvent {
        try NostrProtocol.createBridgeMeshEvent(
            content: content,
            cell: Self.cell,
            senderIdentity: identity ?? NostrIdentity.generate(),
            nickname: "remote",
            radioCopyTag: radioCopyTag
        )
    }

    /// The tag of a radio packet whose signature is 64 copies of `byte`.
    private func radioCopyTag(signatureByte byte: UInt8) throws -> String {
        try #require(MeshMessageIdentity.radioCopyTag(signature: Data(repeating: byte, count: 64)))
    }

    /// The dedup key receivers derive for an event built by `makeRemoteEvent`.
    private func stableID(
        content: String,
        meshSenderID: String = BridgeServiceTests.remoteMeshSenderID,
        meshTimestampMs: UInt64 = BridgeServiceTests.remoteMeshTimestampMs
    ) -> String {
        MeshMessageIdentity.stableID(senderIDHex: meshSenderID, timestampMs: meshTimestampMs, content: content)
    }

    private func makePresenceEvent(cell: String = BridgeServiceTests.cell) throws -> NostrEvent {
        try NostrProtocol.createBridgePresenceEvent(cell: cell, senderIdentity: NostrIdentity.generate())
    }

    private func carrier(
        _ event: NostrEvent,
        direction: NostrCarrierPacket.Direction,
        cell: String = BridgeServiceTests.cell
    ) throws -> NostrCarrierPacket {
        try #require(NostrCarrierPacket(direction: direction, geohash: cell, event: event))
    }

    // MARK: - Lifecycle & rendezvous

    @Test func enablingOpensSubscriptionForCellAndNeighbors() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()

        #expect(fixture.service.activeCell == Self.cell)
        let cells = try #require(fixture.openedSubscriptions.first)
        #expect(cells.first == Self.cell)
        #expect(cells.count == 9) // own cell + 8 neighbors
        #expect(fixture.service.subscribedCells.count == 9)
    }

    @Test func directoryRefreshReopensSubscriptionEvenBeforeFirstSocket() {
        let fixture = Fixture(enabled: true)
        var registered = false
        fixture.service.isSubscriptionRegistered = { registered }

        // Enabled while offline: activeCell is set, initial subscribe dropped by gate.
        fixture.service.refreshRendezvous()
        #expect(fixture.service.activeCell == Self.cell)
        #expect(fixture.openedSubscriptions.count == 1)

        // Discovery recovers while there's still no live socket. Opening the
        // newly available relays must not depend on a preexisting connection.
        fixture.relaysConnected = false
        fixture.service.handleRelayDirectoryRefresh()
        #expect(fixture.openedSubscriptions.count == 2)

        // Once registered, ensureSubscriptionOpen is a no-op.
        registered = true
        fixture.service.ensureSubscriptionOpen()
        #expect(fixture.openedSubscriptions.count == 2)
    }

    @Test func skippedSubscriptionClearsSubscribedCellsUntilRegistered() {
        let fixture = Fixture(enabled: false)
        var registered = false
        fixture.service.isSubscriptionRegistered = { registered }

        // Initial subscribe skips (e.g. empty geo relays): activeCell is saved for
        // retry, subscribedCells stays empty, and opening presence is neither dropped
        // nor stamped into the 30s throttle window.
        fixture.service.setEnabled(true)
        #expect(fixture.service.activeCell == Self.cell)
        #expect(fixture.service.subscribedCells.isEmpty)
        #expect(fixture.published.isEmpty)

        fixture.service.publishPresence()
        #expect(fixture.published.isEmpty)

        // Once registered, ensureSubscriptionOpen tracks all 9 cells so presence can publish.
        var openedBatches: [[String]] = []
        fixture.service.openSubscription = { cells in
            openedBatches.append(cells)
            registered = true
        }
        fixture.service.ensureSubscriptionOpen()
        fixture.service.publishPresence()
        #expect(openedBatches.count == 1)
        #expect(fixture.service.subscribedCells.count == 9)
        #expect(fixture.published.count == 1)
        #expect(fixture.published.first?.event.kind == NostrProtocol.EventKind.geohashPresence.rawValue)

        // Moving to a new cell whose subscription skips closes the prior cell and clears subscribedCells.
        let closedBefore = fixture.closedSubscriptions
        fixture.locationCell = "u4prux"
        fixture.service.openSubscription = { cells in
            openedBatches.append(cells)
            registered = false
        }
        fixture.service.refreshRendezvous()
        #expect(openedBatches.count == 2)
        #expect(fixture.service.activeCell == "u4prux")
        #expect(fixture.closedSubscriptions == closedBefore + 1)
        #expect(fixture.service.subscribedCells.isEmpty)
        #expect(fixture.published.count == 1)

        // Subsequent 4-minute maintenance timer tick recovers same-cell skipped subscription.
        fixture.advance(BridgeService.Limits.presenceIntervalSeconds)
        fixture.service.openSubscription = { cells in
            openedBatches.append(cells)
            registered = true
        }
        fixture.fireScheduledTimers()
        #expect(openedBatches.count == 3)
        #expect(fixture.service.subscribedCells.count == 9)
        fixture.service.publishPresence()
        #expect(fixture.published.count == 2)
    }

    @Test func timerTransitionAndReentrantSwitchKeepSubscribedCellsAccurate() {
        // Re-entrant cell switch inside openSubscription must keep the newer cell's subscribedCells.
        let fixture = Fixture(enabled: false)
        var didSwitch = false
        fixture.service.isSubscriptionRegistered = { true }
        fixture.service.openSubscription = { [weak fixture] _ in
            guard let fixture, !didSwitch else { return }
            didSwitch = true
            fixture.locationCell = "u4prux"
            fixture.service.refreshRendezvous()
        }
        fixture.service.setEnabled(true)
        #expect(fixture.service.activeCell == "u4prux")
        #expect(fixture.service.subscribedCells == Set(["u4prux"] + Geohash.neighbors(of: "u4prux")))

        // Timer tick transitioning to a relay-less cell calls openSubscription once, not twice.
        var registered = true
        var timerOpens: [[String]] = []
        fixture.service.isSubscriptionRegistered = { registered }
        fixture.service.openSubscription = { cells in
            timerOpens.append(cells)
        }
        fixture.locationCell = "u4pruw"
        registered = false
        fixture.advance(BridgeService.Limits.presenceIntervalSeconds)
        fixture.fireScheduledTimers()
        #expect(timerOpens.count == 1)
        #expect(timerOpens.first?.first == "u4pruw")
        #expect(fixture.service.activeCell == "u4pruw")
        #expect(fixture.service.subscribedCells.isEmpty)

        // Following tick on the same cell retries once and restores subscribedCells when registered.
        fixture.service.openSubscription = { cells in
            timerOpens.append(cells)
            registered = true
        }
        fixture.advance(BridgeService.Limits.presenceIntervalSeconds)
        fixture.fireScheduledTimers()
        #expect(timerOpens.count == 2)
        #expect(fixture.service.subscribedCells == Set(["u4pruw"] + Geohash.neighbors(of: "u4pruw")))
    }

    @Test func missingCellRequestsALocationFix() {
        // Field bug: the bridge waited passively for availableChannels,
        // which only flow while some other feature pumps location. Bridging
        // without a cell must ask for a fix itself.
        let fixture = Fixture(enabled: true)
        fixture.locationCell = nil
        fixture.service.refreshRendezvous()

        #expect(fixture.locationFixRequests >= 1)
        #expect(fixture.service.activeCell == nil)

        // The fix lands, channels flow, and the sink re-enters here:
        fixture.locationCell = Self.cell
        fixture.service.refreshRendezvous()
        #expect(fixture.service.activeCell == Self.cell)
    }

    @Test func noLocationFallsBackToMeshAdvertisedCell() {
        let fixture = Fixture(enabled: true)
        fixture.locationCell = nil
        fixture.meshAdvertisedCell = "u4prux"
        fixture.service.refreshRendezvous()

        #expect(fixture.service.activeCell == "u4prux")
    }

    /// No announce or disconnect re-reads a peer's cell, so the maintenance
    /// tick must: the cell follows the reachable gateways, and goes with them.
    @Test func maintenanceTickMovesAndDropsAPeerCell() {
        let fixture = Fixture(enabled: true)
        fixture.locationCell = nil
        fixture.meshAdvertisedCell = "u4prux"
        fixture.service.refreshRendezvous()
        #expect(fixture.service.activeCell == "u4prux")

        fixture.meshAdvertisedCell = "u4pruw"
        fixture.fireScheduledTimers()
        #expect(fixture.service.activeCell == "u4pruw")

        let closedBefore = fixture.closedSubscriptions
        fixture.meshAdvertisedCell = nil
        fixture.fireScheduledTimers()
        #expect(fixture.service.activeCell == nil)
        #expect(fixture.closedSubscriptions == closedBefore + 1)
    }

    @Test func maintenanceTickKeepsTheOwnCellAndAsksForAFix() {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let opened = fixture.openedSubscriptions.count
        let fixRequests = fixture.locationFixRequests

        fixture.fireScheduledTimers()

        #expect(fixture.service.activeCell == Self.cell)
        #expect(fixture.openedSubscriptions.count == opened)
        #expect(fixture.locationFixRequests == fixRequests + 1)
    }

    @Test func ownLocationCellNeedsLocationAccess() {
        let channels = GeohashChannelLevel.allCases.map {
            GeohashChannel(level: $0, geohash: String("u4pruydqqvj".prefix($0.precision)))
        }

        #expect(BridgeService.ownLocationCell(from: channels, permission: .authorized) == Self.cell)
        let withoutAccess: [LocationChannelManager.PermissionState] = [.notDetermined, .denied, .restricted]
        for permission in withoutAccess {
            #expect(BridgeService.ownLocationCell(from: channels, permission: permission) == nil)
        }
    }

    @Test func revokedLocationClosesTheRendezvousUntilAccessReturns() {
        let fixture = Fixture(enabled: true)
        var permission = LocationChannelManager.PermissionState.authorized
        // The last fix stays in the list, so only the permission can close it.
        let lastFix = [GeohashChannel(level: .neighborhood, geohash: Self.cell)]
        fixture.service.locationCell = {
            BridgeService.ownLocationCell(from: lastFix, permission: permission)
        }
        fixture.service.refreshRendezvous()
        #expect(fixture.service.activeCell == Self.cell)

        permission = .denied
        fixture.service.refreshRendezvous()

        #expect(fixture.service.activeCell == nil)
        #expect(fixture.closedSubscriptions == 1)
        // Past the presence throttle, so a live cell would publish again.
        let publishedBeforeRevocation = fixture.published.count
        fixture.advance(BridgeService.Limits.presenceIntervalSeconds)
        fixture.fireScheduledTimers()
        fixture.service.bridgeOutgoing(
            content: "still here?",
            senderPeerID: PeerID(str: "0011223344556677"),
            timestamp: Date()
        )
        #expect(fixture.published.count == publishedBeforeRevocation, "nothing goes to the old cell")

        permission = .authorized
        fixture.service.refreshRendezvous()

        #expect(fixture.service.activeCell == Self.cell)
        #expect(fixture.openedSubscriptions.count == 2)
        #expect(fixture.published.last?.cell == Self.cell, "presence resumes")
    }

    @Test func currentCellTracksWhetherItCameFromOwnLocationOrPeerAnnounce() {
        let fixture = Fixture(enabled: true)
        fixture.locationCell = Self.cell
        fixture.meshAdvertisedCell = Self.cell
        fixture.service.refreshRendezvous()

        #expect(fixture.service.activeCell == Self.cell)
        #expect(fixture.service.isCurrentCellFromOwnLocation == true)

        // Revoking own location while a peer still advertises the same cell
        // switches provenance to peer-advertised so bridging without location
        // access is not blocked by location-authorization pruning.
        fixture.locationCell = nil
        fixture.service.refreshRendezvous()

        #expect(fixture.service.activeCell == Self.cell)
        #expect(fixture.service.isCurrentCellFromOwnLocation == false)

        fixture.service.resetForPanic()
        #expect(fixture.service.isCurrentCellFromOwnLocation == false)
    }

    /// Only this device's own events in a cell from its own fix depend on
    /// location access. A carried deposit is a peer's event for the peer's
    /// cell: a revocation must not drop it, in this cell or another one.
    @Test func onlyOwnEventsInOwnLocationCellArePublishedAsFromOwnLocation() throws {
        let fixture = Fixture(enabled: true) // own cell; enabling publishes presence
        let ownPresence = try #require(fixture.published.first {
            $0.event.kind == NostrProtocol.EventKind.geohashPresence.rawValue
        })
        fixture.service.bridgeOutgoing(content: "mine", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())
        let ownMessage = try #require(fixture.publishedMessages.last)

        let sameCell = try makeRemoteEvent()
        let otherCell = try makeRemoteEvent(cell: "9q8yyk")
        let queuedWhileOffline = try makeRemoteEvent()
        fixture.service.handleMeshCarrier(try carrier(sameCell, direction: .toBridge), from: PeerID(str: "aabbccdd00112233"), directedToUs: true)
        fixture.service.handleMeshCarrier(try carrier(otherCell, direction: .toBridge, cell: "9q8yyk"), from: PeerID(str: "aabbccdd00112244"), directedToUs: true)
        fixture.relaysConnected = false
        fixture.service.handleMeshCarrier(try carrier(queuedWhileOffline, direction: .toBridge), from: PeerID(str: "aabbccdd00112255"), directedToUs: true)
        fixture.relaysConnected = true
        fixture.service.flushQueuedUplinks()

        #expect(fixture.publishedFromOwnLocation[ownPresence.event.id] == true)
        #expect(fixture.publishedFromOwnLocation[ownMessage.event.id] == true)
        for carried in [sameCell, otherCell, queuedWhileOffline] {
            #expect(fixture.publishedFromOwnLocation[carried.id] == false)
        }

        // A cell from a bridge peer: this device's own events do not depend on
        // location access either.
        fixture.locationCell = nil
        fixture.meshAdvertisedCell = "u4prux"
        fixture.service.refreshRendezvous()
        fixture.advance(BridgeService.Limits.presenceIntervalSeconds)
        fixture.service.publishPresence()
        fixture.service.bridgeOutgoing(content: "mine too", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())
        let inPeerCell = fixture.published.filter { $0.cell == "u4prux" }
        #expect(inPeerCell.count == 2)
        for item in inPeerCell {
            #expect(fixture.publishedFromOwnLocation[item.event.id] == false)
        }
    }

    @Test func disablingClosesSubscriptionAndClearsState() {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.service.setEnabled(false)

        #expect(fixture.closedSubscriptions >= 1)
        #expect(fixture.service.activeCell == nil)
        #expect(fixture.service.bridgedPeerCount == 0)
    }

    @Test func togglePersistsAcrossInstances() {
        let fixture = Fixture(enabled: true)
        let revived = BridgeService(defaults: fixture.defaults)
        #expect(revived.isEnabled)
    }

    // MARK: - Outgoing

    @Test func outgoingPublishesSignedRendezvousEventWithTheRadioPacketTag() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let sender = PeerID(str: "0011223344556677")
        let timestamp = Date()
        let tag = try radioCopyTag(signatureByte: 0x51)
        // The transport holds the tag under the ID that sender, wire
        // timestamp and content derive, the ID a receiver gives the packet.
        let radioMessageID = MeshMessageIdentity.stableID(
            senderIDHex: sender.id,
            timestampMs: MeshMessageIdentity.millisecondTimestamp(timestamp),
            content: "hello hill"
        )
        fixture.radioCopyTags[radioMessageID] = tag

        fixture.service.bridgeOutgoing(content: "hello hill", senderPeerID: sender, timestamp: timestamp)

        let published = try #require(fixture.published.last)
        #expect(published.cell == Self.cell)
        #expect(published.event.isValidSignature())
        #expect(published.event.content == "hello hill")
        #expect(published.event.tags == [["r", Self.cell], ["n", "tester"], ["m", tag]])
    }

    @Test func outgoingWithoutASignedRadioPacketCarriesNoHint() throws {
        // No packet went out (or the transport signs nothing): there is no
        // radio copy to pair with, so the copy goes out without an `m` tag
        // rather than with coordinates that name the sender.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()

        fixture.service.bridgeOutgoing(content: "hello hill", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())

        let published = try #require(fixture.publishedMessages.last)
        #expect(published.event.tags == [["r", Self.cell], ["n", "tester"]])
    }

    @Test func copyIsNotPublishedWhenTheBridgeIsSwitchedOffBeforeItsTagArrives() throws {
        // The transport signs the radio packet off the main actor and hands
        // the tag back later. Switching the bridge off in between must win.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        var pending: [@MainActor @Sendable (String?) -> Void] = []
        fixture.service.sentRadioCopyTag = { _, completion in pending.append(completion) }
        let tag = try radioCopyTag(signatureByte: 0x52)

        fixture.service.bridgeOutgoing(content: "one", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())
        #expect(fixture.publishedMessages.isEmpty)
        try #require(pending.count == 1)
        pending[0](tag)
        #expect(fixture.publishedMessages.count == 1)

        fixture.service.bridgeOutgoing(content: "two", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())
        fixture.service.setEnabled(false)
        try #require(pending.count == 2)
        pending[1](tag)
        #expect(fixture.publishedMessages.count == 1)
    }

    /// How the bridge goes off and comes on again while a tag is awaited.
    enum OffAndOnAgain: CaseIterable {
        case switchedOffAndOn
        case stealthModeEnteredAndLeft
        case panicWipeThenSwitchedOn
    }

    @Test(arguments: OffAndOnAgain.allCases, [true, false])
    func copyFromBeforeTheBridgeWentOffIsNotPublishedOnceItIsOnAgain(
        _ interruption: OffAndOnAgain,
        relaysConnected: Bool
    ) throws {
        // The transport hands the tag back on a later main-actor turn, with
        // no bound on how much later. The bridge can go off and come on again
        // in the same cell before that, and after a panic wipe it signs with
        // another identity. What was sent before must not follow.
        let center = NotificationCenter()
        let fixture = Fixture(enabled: true, notificationCenter: center)
        fixture.service.refreshRendezvous()
        fixture.relaysConnected = relaysConnected
        fixture.bridgePeers = [PeerID(str: "abcdef0123456789")]
        var pending: [@MainActor @Sendable (String?) -> Void] = []
        fixture.service.sentRadioCopyTag = { _, completion in pending.append(completion) }
        let sender = PeerID(str: "0011223344556677")

        fixture.service.bridgeOutgoing(content: "before", senderPeerID: sender, timestamp: Date())
        switch interruption {
        case .switchedOffAndOn:
            fixture.service.setEnabled(false)
            fixture.service.setEnabled(true)
        case .stealthModeEnteredAndLeft:
            // The stored switch stays on, so leaving Stealth Mode is enough.
            for mode in [PrivacyMode.stealth, .everyday] {
                fixture.defaults.set(mode.rawValue, forKey: PrivacyModeSettings.modeKey)
                center.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
                #expect(fixture.service.isEnabled == (mode == .everyday))
            }
        case .panicWipeThenSwitchedOn:
            fixture.service.resetForPanic()
            fixture.service.setEnabled(true)
        }
        #expect(fixture.service.isEnabled)
        #expect(fixture.service.activeCell == Self.cell)
        fixture.service.bridgeOutgoing(content: "after", senderPeerID: sender, timestamp: Date())

        try #require(pending.count == 2)
        pending[0](try radioCopyTag(signatureByte: 0x52))
        pending[1](try radioCopyTag(signatureByte: 0x53))

        let published = fixture.publishedMessages.map(\.event.content)
        let deposited = try fixture.uplinkSends.map {
            try #require(NostrCarrierPacket.decode($0.payload)?.event()).content
        }
        #expect(published == (relaysConnected ? ["after"] : []))
        #expect(deposited == (relaysConnected ? [] : ["after"]))
    }

    /// How access to this device's location ends while a tag is awaited.
    enum LocationLoss: CaseIterable {
        case revoked
        case revokedButNotHandledYet
        case revokedAndGrantedAgain
    }

    @Test(arguments: LocationLoss.allCases, [true, false])
    func copyForTheOwnLocationCellIsNotSentAfterLocationAccessEnds(
        _ loss: LocationLoss,
        relaysConnected: Bool
    ) throws {
        // A nearby bridge advertises the cell of this device's own location,
        // so the cell stays the same when the user revokes location access.
        let fixture = Fixture(enabled: true)
        fixture.locationCell = Self.cell
        fixture.meshAdvertisedCell = Self.cell
        fixture.service.refreshRendezvous()
        fixture.relaysConnected = relaysConnected
        fixture.bridgePeers = [PeerID(str: "abcdef0123456789")]
        var pending: [@MainActor @Sendable (String?) -> Void] = []
        fixture.service.sentRadioCopyTag = { _, completion in pending.append(completion) }
        let sender = PeerID(str: "0011223344556677")

        fixture.service.bridgeOutgoing(content: "before", senderPeerID: sender, timestamp: Date())
        fixture.locationCell = nil
        switch loss {
        case .revoked:
            fixture.service.refreshRendezvous()
        case .revokedButNotHandledYet:
            break
        case .revokedAndGrantedAgain:
            fixture.service.refreshRendezvous()
            fixture.locationCell = Self.cell
            fixture.service.refreshRendezvous()
        }
        #expect(fixture.service.activeCell == Self.cell)
        try #require(pending.count == 1)
        pending[0](try radioCopyTag(signatureByte: 0x52))
        #expect(fixture.publishedMessages.isEmpty)
        #expect(fixture.uplinkSends.isEmpty)

        // What the user sends from now on goes out for the cell as it is.
        fixture.service.refreshRendezvous()
        fixture.service.bridgeOutgoing(content: "after", senderPeerID: sender, timestamp: Date())
        try #require(pending.count == 2)
        pending[1](try radioCopyTag(signatureByte: 0x53))

        let published = fixture.publishedMessages
        let deposited = try fixture.uplinkSends.map {
            try #require(NostrCarrierPacket.decode($0.payload)?.event()).content
        }
        #expect(published.map(\.event.content) == (relaysConnected ? ["after"] : []))
        #expect(deposited == (relaysConnected ? [] : ["after"]))
        for item in published {
            #expect(fixture.publishedFromOwnLocation[item.event.id] == (loss == .revokedAndGrantedAgain))
        }
    }

    @Test func copyForAnAdvertisedCellStaysOneWhenTheOwnLocationArrives() throws {
        // The user sent it for the cell that a nearby bridge advertised, so
        // it needs no location access, also not once this device has a fix.
        let fixture = Fixture(enabled: true)
        fixture.locationCell = nil
        fixture.meshAdvertisedCell = Self.cell
        fixture.service.refreshRendezvous()
        var pending: [@MainActor @Sendable (String?) -> Void] = []
        fixture.service.sentRadioCopyTag = { _, completion in pending.append(completion) }

        fixture.service.bridgeOutgoing(content: "hello hill", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())
        fixture.locationCell = Self.cell
        fixture.service.refreshRendezvous()
        #expect(fixture.service.isCurrentCellFromOwnLocation)
        try #require(pending.count == 1)
        pending[0](try radioCopyTag(signatureByte: 0x52))

        let published = try #require(fixture.publishedMessages.last)
        #expect(published.event.content == "hello hill")
        #expect(fixture.publishedFromOwnLocation[published.event.id] == false)
    }

    @Test func meshTagStaysPerMessageUniqueForOldParsers() throws {
        // v1.7.0 parsers take m[1] unconditionally as the dedup key whenever
        // the tag has >= 2 elements. A constant m[1] would make old receivers
        // inject-dedup away every message from a sender after their first,
        // so element 1 must be unique per message. Each radio packet has its
        // own signature, and so its own tag.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let sender = PeerID(str: "0011223344556677")
        let timestamp = Date()
        let timestampMs = MeshMessageIdentity.millisecondTimestamp(timestamp)
        let tags = try [radioCopyTag(signatureByte: 0x01), radioCopyTag(signatureByte: 0x02)]
        for (content, tag) in zip(["first", "second"], tags) {
            fixture.radioCopyTags[MeshMessageIdentity.stableID(
                senderIDHex: sender.id,
                timestampMs: timestampMs,
                content: content
            )] = tag
        }

        fixture.service.bridgeOutgoing(content: "first", senderPeerID: sender, timestamp: timestamp)
        fixture.service.bridgeOutgoing(content: "second", senderPeerID: sender, timestamp: timestamp)

        // Old-parser extraction: m[1] of the first `m` tag with >= 2 elements.
        let oldParserKeys = fixture.publishedMessages.compactMap {
            $0.event.tags.first(where: { $0.count >= 2 && $0[0] == "m" })?[1]
        }
        #expect(oldParserKeys == tags)
        #expect(oldParserKeys[0] != oldParserKeys[1])
    }

    @Test func nearbyOnlySuppressesTheBridgedCopy() {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.service.nearbyOnly = true

        fixture.service.bridgeOutgoing(content: "just us", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())

        #expect(fixture.publishedMessages.isEmpty)
        #expect(fixture.uplinkSends.isEmpty)
    }

    @Test func outgoingWithoutRelaysDepositsWithBridgePeer() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.relaysConnected = false
        fixture.bridgePeers = [PeerID(str: "abcdef0123456789")]

        fixture.service.bridgeOutgoing(content: "no internet here", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())

        #expect(fixture.publishedMessages.isEmpty)
        let sent = try #require(fixture.uplinkSends.first)
        let carrier = try #require(NostrCarrierPacket.decode(sent.payload))
        #expect(carrier.direction == .toBridge)
        #expect(carrier.geohash == Self.cell)
    }

    @Test func ownRelayBackfilledEventIsIgnoredAfterRestart() throws {
        // Field bug: a relaunch wipes the published-ID cache, and relay
        // backfill then re-delivered the device's own pre-restart events as
        // "bridged". Self-recognition by the deterministic rendezvous pubkey
        // must catch them with no cache state at all.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let ownOldEvent = try makeRemoteEvent(
            content: "sent before the restart",
            meshSenderID: "0011223344556677",
            identity: fixture.identity // == deriveIdentity(cell)
        )

        fixture.service.handleRendezvousEvent(ownOldEvent)

        #expect(fixture.injected.isEmpty)
        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.service.bridgedPeerCount == 0)
    }

    @Test func ownEventComingBackFromSubscriptionIsIgnored() {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.service.bridgeOutgoing(content: "echo me", senderPeerID: PeerID(str: "0011223344556677"), timestamp: Date())
        let ownEvent = fixture.published[0].event

        fixture.service.handleRendezvousEvent(ownEvent)

        #expect(fixture.injected.isEmpty)
        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.service.bridgedPeerCount == 0)
    }

    // MARK: - Subscription ingress

    @Test func remoteMessageInjectsAndDownlinks() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        fixture.service.handleRendezvousEvent(event)

        #expect(fixture.injected.count == 1)
        #expect(fixture.injected.first?.content == event.content)
        #expect(fixture.injected.first?.messageID == event.id)
        #expect(fixture.injected.first?.senderNickname == "remote#\(event.pubkey.suffix(4))")
        #expect(fixture.service.bridgedPeerCount == 1)
        // Serving duty: after the jitter holdoff, the remote event rides out
        // as a fromBridge broadcast — one switch, no gateway toggle.
        #expect(fixture.broadcasts.isEmpty)
        fixture.fireScheduledTimers()
        let broadcast = try #require(fixture.broadcasts.first)
        let carrier = try #require(NostrCarrierPacket.decode(broadcast))
        #expect(carrier.direction == .fromBridge)
    }

    @Test func jitterHoldoffSuppressesAlreadyBroadcastEvents() throws {
        // Two gateways, one island: while our drain waits out the jitter,
        // the other gateway's fromBridge broadcast arrives — ours must yield.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        fixture.service.handleRendezvousEvent(event) // queued behind jitter
        fixture.service.handleMeshCarrier(
            try carrier(event, direction: .fromBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: false
        )
        fixture.fireScheduledTimers()

        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.injected.count == 1) // rendered once, either path
    }

    @Test func neighborCellEventIsAccepted() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let neighbor = try #require(Geohash.neighbors(of: Self.cell).first)
        let event = try makeRemoteEvent(cell: neighbor)

        fixture.service.handleRendezvousEvent(event)

        #expect(fixture.injected.count == 1)
    }

    @Test func outOfRingCellEventIsRejected() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent(cell: "9q8yyk")

        fixture.service.handleRendezvousEvent(event)

        #expect(fixture.injected.isEmpty)
        #expect(fixture.broadcasts.isEmpty)
    }

    @Test func locallySeenMessageIsNeitherInjectedNorDownlinked() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "heard on the radio"
        // The radio copy's timeline row keys on the same derived stable ID.
        fixture.locallySeenMessageIDs = [stableID(content: content)]
        let event = try makeRemoteEvent(content: content)

        fixture.service.handleRendezvousEvent(event)

        // The island already heard this over radio: no duplicate render or
        // wasted airtime. The public hint cannot attribute the Nostr signer,
        // so it does not mutate participant state either.
        #expect(fixture.injected.isEmpty)
        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.service.bridgedPeerCount == 0)
    }

    @Test func bridgeFirstThenAuthenticatedRadioReplacesAliasesAndCancelsDownlink() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "bridge arrived first"
        let radioMessageID = stableID(content: content)
        let event = try makeRemoteEvent(content: content)

        fixture.service.handleRendezvousEvent(event)
        #expect(fixture.injected.map(\.messageID) == [event.id])
        #expect(fixture.service.bridgedPeerCount == 1)

        // This entry point is called only after the BLE packet signature has
        // authenticated. The radio row must win; the public m-tag hint is not
        // trusted enough to suppress it.
        fixture.service.handleAuthenticatedRadioMessage(messageID: radioMessageID, radioCopyTag: nil)
        fixture.fireScheduledTimers()

        #expect(fixture.removedInjectedMessageIDs == [event.id])
        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.service.bridgedPeerCount == 1)

        // A different signer copying the same public mesh coordinates after
        // radio authentication cannot put a bridge alias back into the row.
        fixture.service.handleRendezvousEvent(try makeRemoteEvent(content: content))
        #expect(fixture.injected.count == 1)
    }

    @Test func heardRadioPacketHidesItsTaggedBridgedCopy() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "heard on the radio"
        let radioMessageID = stableID(content: content)
        let tag = try radioCopyTag(signatureByte: 0x61)

        fixture.service.handleAuthenticatedRadioMessage(messageID: radioMessageID, radioCopyTag: tag)
        fixture.service.handleRendezvousEvent(try makeTaggedEvent(content: content, radioCopyTag: tag))
        fixture.fireScheduledTimers()

        // One row, the radio one, and no airtime spent on the copy.
        #expect(fixture.injected.isEmpty)
        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.service.bridgedPeerCount == 0)
    }

    @Test func radioCopyTagIsKnownForAsManyMessagesAsTheTimelineHolds() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        func hearRadioPacket(_ index: Int) throws -> (content: String, tag: String) {
            let content = "busy mesh \(index)"
            let radioMessageID = stableID(content: content)
            let tag = try #require(MeshMessageIdentity.radioCopyTag(signature: Data("signature \(index)".utf8)))
            fixture.service.handleAuthenticatedRadioMessage(messageID: radioMessageID, radioCopyTag: tag)
            return (content, tag)
        }

        // The oldest message is still the first row of a full timeline.
        let oldest = try hearRadioPacket(0)
        for index in 1..<TransportConfig.meshTimelineCap {
            _ = try hearRadioPacket(index)
        }
        fixture.service.handleRendezvousEvent(
            try makeTaggedEvent(content: oldest.content, radioCopyTag: oldest.tag)
        )
        fixture.fireScheduledTimers()

        // The timeline knows message IDs only. It cannot answer for a tag.
        #expect(fixture.injected.isEmpty)
        #expect(fixture.broadcasts.isEmpty)
    }

    // MARK: Tags of radio messages still shown

    /// More radio messages than the timeline holds, several times over, so
    /// that whatever the bridge keeps per message has to let some go.
    nonisolated private static let moreThanTheTimelineHolds = 3 * TransportConfig.meshTimelineCap

    /// The bridged copy of a radio message this device heard arrives from a
    /// relay, and the downlink holdoff runs out. The device already has the
    /// message: no second row, no airtime. A copy of a message it never heard
    /// is shown and carried once, so the bridge was listening.
    private func expectBridgedCopyIsADuplicate(
        of content: String,
        tag: String,
        on fixture: Fixture,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        fixture.service.handleRendezvousEvent(try makeTaggedEvent(content: content, radioCopyTag: tag))
        fixture.fireScheduledTimers()
        #expect(fixture.injected.isEmpty, "the copy became a second row", sourceLocation: sourceLocation)
        #expect(fixture.broadcasts.isEmpty, "the copy was sent to the mesh", sourceLocation: sourceLocation)

        let shownBefore = fixture.injected.count
        let carriedBefore = fixture.broadcasts.count
        let neverHeard = try makeTaggedEvent(
            content: "from another island",
            radioCopyTag: radioCopyTag(signatureByte: 0xC4)
        )
        fixture.service.handleRendezvousEvent(neverHeard)
        fixture.fireScheduledTimers()
        #expect(
            fixture.injected.dropFirst(shownBefore).map(\.messageID) == [neverHeard.id],
            sourceLocation: sourceLocation
        )
        #expect(fixture.broadcasts.count == carriedBefore + 1, sourceLocation: sourceLocation)
    }

    /// The timeline keeps the newest timestamps, not the latest arrivals. A
    /// neighbour's sync replay hands over a room's history after a message
    /// that was sent just now: the new message stays the last row however
    /// much history follows it, so its bridged copy stays a duplicate.
    @Test func shownRadioMessageKeepsItsTagThroughAReplayOfOlderMessages() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let now = Date()
        let recent = try fixture.hearOnRadio("sent just now", sentAt: now)

        // The history arrives in no particular order: each message is some
        // number of seconds older than the recent one, every age once.
        let count = Self.moreThanTheTimelineHolds
        for index in 0..<count {
            let age = (index * 7919) % count + 1
            try fixture.hearOnRadio("history \(age)", sentAt: now.addingTimeInterval(-TimeInterval(age)))
        }
        let rows = fixture.meshTimeline.conversation(for: .mesh).messages
        #expect(rows.count == TransportConfig.meshTimelineCap)
        #expect(rows.last?.id == recent.messageID)

        try expectBridgedCopyIsADuplicate(of: "sent just now", tag: recent.tag, on: fixture)
    }

    /// The bridge is told about a radio message before the app decides
    /// whether to show it. One peer can sign message after message: the
    /// rate limit hides them, and none of them takes the place of a row.
    @Test func shownRadioMessageKeepsItsTagThroughAFloodOfHiddenMessages() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let now = Date()
        let recent = try fixture.hearOnRadio("sent just now", sentAt: now)

        for index in 1...Self.moreThanTheTimelineHolds {
            try fixture.hearOnRadio("flood \(index)", sentAt: now.addingTimeInterval(TimeInterval(index)), row: .hidden)
        }
        #expect(fixture.meshTimeline.conversation(for: .mesh).messages.map(\.id) == [recent.messageID])

        try expectBridgedCopyIsADuplicate(of: "sent just now", tag: recent.tag, on: fixture)
    }

    /// The app commits rows in batches. Between the bridge being told and
    /// the commit the row is not in the timeline yet, and it is not gone.
    @Test func radioMessageWaitingForTheTimelineKeepsItsTag() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let now = Date()
        let recent = try fixture.hearOnRadio("sent just now", sentAt: now, row: .waiting)

        for index in 1...Self.moreThanTheTimelineHolds {
            try fixture.hearOnRadio("flood \(index)", sentAt: now.addingTimeInterval(TimeInterval(index)), row: .hidden)
        }
        #expect(fixture.rowsWaitingForTheTimeline.map(\.id) == [recent.messageID])

        try expectBridgedCopyIsADuplicate(of: "sent just now", tag: recent.tag, on: fixture)
    }

    /// A message the app hides, as from a blocked sender, has no row to go
    /// by, and its bridged copy must not bring it in through the bridge. Its
    /// tag is kept while it is one of the latest tags heard, as many as a
    /// timeline has rows, also when every later message becomes a row and
    /// the timeline is full.
    @Test func hiddenRadioMessageKeepsItsTagThroughATimelineOfLaterMessages() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let rowCap = TransportConfig.meshTimelineCap
        let start = Date()
        var sentAt = start
        func hear(_ content: String, row: Fixture.RadioRow) throws -> String {
            sentAt = sentAt.addingTimeInterval(1)
            return try fixture.hearOnRadio(content, sentAt: sentAt, row: row).tag
        }

        for index in 0..<rowCap { _ = try hear("before \(index)", row: .shown) }
        let hiddenTag = try hear("from a blocked sender", row: .hidden)
        for index in 1..<rowCap { _ = try hear("after \(index)", row: .shown) }
        #expect(fixture.meshTimeline.conversation(for: .mesh).messages.count == rowCap)

        try expectBridgedCopyIsADuplicate(of: "from a blocked sender", tag: hiddenTag, on: fixture)
    }

    /// The row leaves the batch for the timeline, and the tag stays with
    /// it: before the commit, across it and after it.
    @Test func radioMessageKeepsItsTagFromTheBatchIntoTheTimeline() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let now = Date()
        let recent = try fixture.hearOnRadio("sent just now", sentAt: now, row: .waiting)

        for index in 1...Self.moreThanTheTimelineHolds {
            try fixture.hearOnRadio("flood \(index)", sentAt: now.addingTimeInterval(TimeInterval(index)), row: .hidden)
        }
        fixture.commitWaitingRows()
        #expect(fixture.rowsWaitingForTheTimeline.isEmpty)
        #expect(fixture.meshTimeline.conversation(for: .mesh).messages.map(\.id) == [recent.messageID])
        for index in 1...Self.moreThanTheTimelineHolds {
            try fixture.hearOnRadio("later flood \(index)", sentAt: now.addingTimeInterval(TimeInterval(index)), row: .hidden)
        }

        try expectBridgedCopyIsADuplicate(of: "sent just now", tag: recent.tag, on: fixture)
    }

    /// A room that goes on talking: each message becomes the last row and,
    /// once the timeline is full, pushes the first row out. The tags the
    /// bridge keeps for rows follow the rows. They do not grow with the
    /// number of messages heard, and they go when the rows go.
    @Test func tagsKeptForRowsAreReleasedWhenTheRowsLeave() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let rowCap = TransportConfig.meshTimelineCap
        // A quarter of a timeline may gather on top of the rows before the
        // bridge next lets tags go.
        let slack = rowCap / 4
        let start = Date()
        var heard: [(content: String, tag: String)] = []
        var mostTagsHeld = 0
        func hear(_ row: Fixture.RadioRow) throws {
            let content = "room \(heard.count)"
            let sentAt = start.addingTimeInterval(TimeInterval(heard.count))
            let tag = try fixture.hearOnRadio(content, sentAt: sentAt, row: row).tag
            heard.append((content, tag))
            mostTagsHeld = max(mostTagsHeld, fixture.service.rowRadioCopyTagCount)
        }

        // Rows leave because newer rows take their place.
        for _ in 0..<Self.moreThanTheTimelineHolds { try hear(.shown) }
        #expect(fixture.meshTimeline.conversation(for: .mesh).messages.count == rowCap)
        #expect(fixture.service.rowRadioCopyTagCount >= rowCap)
        #expect(mostTagsHeld <= rowCap + slack)

        // Rows leave because the user clears the channel, and the messages
        // that follow are hidden: no row is left, and no tag is kept for one.
        fixture.meshTimeline.clear(.mesh)
        for _ in 0..<Self.moreThanTheTimelineHolds { try hear(.hidden) }
        #expect(fixture.service.rowRadioCopyTagCount <= slack)

        // The room talks on, and then a run of hidden messages follows, as
        // long as the timeline, so that only a tag kept for a row is left.
        mostTagsHeld = 0
        for _ in 0..<Self.moreThanTheTimelineHolds { try hear(.shown) }
        let oldestShown = heard[heard.count - rowCap]
        for _ in 0..<rowCap { try hear(.hidden) }
        #expect(mostTagsHeld <= rowCap + slack)
        #expect(fixture.meshTimeline.conversation(for: .mesh).messages.first?.content == oldestShown.content)
        try expectBridgedCopyIsADuplicate(of: oldestShown.content, tag: oldestShown.tag, on: fixture)
    }

    /// Only its sender can sign a message, and the sender can sign the same
    /// one as often as it likes: every packet has its own tag, and all of
    /// them belong to one row. The row keeps one tag, the first heard.
    @Test func rowKeepsOneTagHoweverOftenItsSenderSignsTheMessage() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let now = Date()
        let first = try fixture.hearOnRadio("said once", sentAt: now)
        var mostTagsHeld = 0
        for packet in 1...Self.moreThanTheTimelineHolds {
            try fixture.hearOnRadio("said once", sentAt: now, packet: packet)
            mostTagsHeld = max(mostTagsHeld, fixture.service.rowRadioCopyTagCount)
        }
        #expect(fixture.meshTimeline.conversation(for: .mesh).messages.map(\.id) == [first.messageID])
        // The one row, and the quarter of a timeline that may gather on top
        // before the bridge next lets tags go.
        #expect(mostTagsHeld <= 1 + TransportConfig.meshTimelineCap / 4)

        try expectBridgedCopyIsADuplicate(of: "said once", tag: first.tag, on: fixture)
    }

    @Test func taggedBridgedCopyIsReplacedWhenItsRadioPacketArrives() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "bridge arrived first"
        let radioMessageID = stableID(content: content)
        let tag = try radioCopyTag(signatureByte: 0x62)
        let event = try makeTaggedEvent(content: content, radioCopyTag: tag)

        fixture.service.handleRendezvousEvent(event)
        #expect(fixture.injected.map(\.messageID) == [event.id])

        // The packet authenticates and is delivered with its tag.
        fixture.service.handleAuthenticatedRadioMessage(messageID: radioMessageID, radioCopyTag: tag)
        fixture.fireScheduledTimers()

        #expect(fixture.removedInjectedMessageIDs == [event.id])
        #expect(fixture.broadcasts.isEmpty)
    }

    @Test func anotherRadioPacketWithTheSameWordsDoesNotClaimATaggedCopy() throws {
        // A peer on this island repeats a remote message word for word, with
        // the same timestamp. Its packet has its own signature, so its own
        // tag: it neither hides nor replaces the bridged row, and the remote
        // message keeps its own attribution.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "meet at the fountain"
        let event = try makeTaggedEvent(content: content, radioCopyTag: radioCopyTag(signatureByte: 0x63))
        let echoMessageID = stableID(content: content, meshSenderID: "00000000000000aa")
        let echoTag = try radioCopyTag(signatureByte: 0x64)

        fixture.service.handleRendezvousEvent(event)
        fixture.service.handleAuthenticatedRadioMessage(messageID: echoMessageID, radioCopyTag: echoTag)
        #expect(fixture.injected.map(\.messageID) == [event.id])
        #expect(fixture.removedInjectedMessageIDs.isEmpty)

        // Same when the echo is heard before the bridged copy.
        let later = try makeTaggedEvent(content: content, radioCopyTag: radioCopyTag(signatureByte: 0x65))
        fixture.service.handleRendezvousEvent(later)
        #expect(fixture.injected.map(\.messageID) == [event.id, later.id])
    }

    @Test func quotedMeshMessageIDIsNotARadioCopyTag() throws {
        // The mesh message ID derives from public coordinates. An event that
        // puts it where the tag goes has not shown that it holds the packet.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "heard on the radio"
        let radioMessageID = stableID(content: content)
        fixture.locallySeenMessageIDs = [radioMessageID]
        fixture.service.handleAuthenticatedRadioMessage(messageID: radioMessageID, radioCopyTag: nil)

        let event = try makeTaggedEvent(content: content, radioCopyTag: radioMessageID)
        fixture.service.handleRendezvousEvent(event)

        #expect(fixture.injected.map(\.messageID) == [event.id])
    }

    @Test func disablingBridgeDoesNotForgetAliasNeededByLaterRadioCopy() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let content = "radio arrives after opt-out"
        let event = try makeRemoteEvent(content: content)

        fixture.service.handleRendezvousEvent(event)
        fixture.service.setEnabled(false)
        fixture.service.handleAuthenticatedRadioMessage(messageID: stableID(content: content), radioCopyTag: nil)

        #expect(fixture.removedInjectedMessageIDs == [event.id])
    }

    @Test func aliasPruningUsesExactRowLivenessWithoutDeletingHistory() throws {
        let fixture = Fixture(enabled: true, verifyEventSignature: { _ in true })
        fixture.service.refreshRendezvous()

        func event(index: Int) -> NostrEvent {
            let senderID = String(format: "%016llx", UInt64(index + 1))
            let content = "bridge overflow \(index)"
            let timestampMs = UInt64(1_750_000_000_000) + UInt64(index)
            var event = NostrEvent(
                pubkey: String(format: "%064llx", UInt64(index + 1)),
                createdAt: Date(),
                kind: .ephemeralEvent,
                tags: [
                    ["r", Self.cell],
                    ["n", "remote"],
                    ["m", "unused", senderID, String(timestampMs)]
                ],
                content: content
            )
            event.id = String(format: "%064llx", UInt64(index + 10_000))
            event.sig = String(repeating: "0", count: 128)
            return event
        }

        let oldest = event(index: 0)
        fixture.service.handleRendezvousEvent(oldest)
        for index in 1...BridgeService.Limits.maxTrackedEventIDs {
            if index.isMultiple(of: 500) { fixture.advance(61) }
            fixture.service.handleRendezvousEvent(event(index: index))
        }

        // The loop/dedup caches are intentionally smaller, but valid ingress
        // through that boundary must not delete a still-visible bridge row.
        #expect(fixture.removedInjectedMessageIDs.isEmpty)

        for index in (BridgeService.Limits.maxTrackedEventIDs + 1)..<BridgeService.Limits.maxTrackedRadioAliases {
            if index.isMultiple(of: 500) { fixture.advance(61) }
            fixture.service.handleRendezvousEvent(event(index: index))
        }

        // Timestamp-order trimming need not match arrival order. Model the
        // store having evicted a middle-arrival row, then exceed alias capacity.
        let noLongerVisibleID = event(index: 700).id
        fixture.injectedPresenceOverride = { $0 != noLongerVisibleID }
        fixture.service.handleRendezvousEvent(event(index: BridgeService.Limits.maxTrackedRadioAliases))

        // Pruning discarded only proof for a row already absent. It never
        // invokes active row deletion, and the still-visible oldest row keeps
        // its radio-replacement proof despite out-of-order timestamps.
        #expect(fixture.removedInjectedMessageIDs.isEmpty)
        fixture.service.handleAuthenticatedRadioMessage(
            messageID: stableID(
                content: oldest.content,
                meshSenderID: "0000000000000001",
                meshTimestampMs: 1_750_000_000_000
            ),
            radioCopyTag: nil
        )
        #expect(fixture.removedInjectedMessageIDs == [oldest.id])
    }

    @Test func copiedRadioHintCannotMakeSignerStickyLocal() throws {
        // A remote signer can copy public radio coordinates and content. That
        // suppresses only the duplicate row; it cannot mark the signing key as
        // local and hide the signer's later bridge traffic from the people UI.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let identity = try NostrIdentity.generate()
        let content = "island echo"
        fixture.locallySeenMessageIDs = [stableID(content: content)]

        fixture.service.handleRendezvousEvent(try makeRemoteEvent(content: content, identity: identity))
        #expect(fixture.service.bridgedPeerCount == 0)

        fixture.service.handleRendezvousEvent(try makeRemoteEvent(
            content: "not on the radio yet",
            meshTimestampMs: Self.remoteMeshTimestampMs + 1,
            identity: identity
        ))
        #expect(fixture.service.bridgedPeerCount == 1)
    }

    @Test func spoofedOriginCoordinatesCannotSuppressTheGenuineMessage() throws {
        // Attack: copy the victim's exact content + mesh sender + timestamp,
        // then sign under another Nostr key and arrive first. Public mesh
        // coordinates are only a radio-copy hint; signed event IDs own bridge
        // dedup, so the attacker cannot reserve the genuine event's slot.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let spoof = try makeRemoteEvent(content: "the exact victim message")
        let genuine = try makeRemoteEvent(content: "the exact victim message")

        fixture.service.handleRendezvousEvent(spoof)
        fixture.service.handleRendezvousEvent(genuine)

        #expect(fixture.injected.count == 2)
        #expect(fixture.injected.map(\.messageID) == [spoof.id, genuine.id])
        #expect(fixture.injected.map(\.senderNickname) == [
            "remote#\(spoof.pubkey.suffix(4))",
            "remote#\(genuine.pubkey.suffix(4))"
        ])
    }

    @Test func forgedStableIDElementIsNeverTrusted() throws {
        // Element 1 of the `m` tag exists only for old parsers. An event
        // claiming the genuine message's stable ID there — over different
        // content — must still key on its signed event ID, so it cannot
        // pre-poison the genuine message's dedup slot.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let genuineID = stableID(content: "the real message")
        let identity = try NostrIdentity.generate()
        let forged = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: [
                ["r", Self.cell],
                ["m", genuineID, Self.remoteMeshSenderID, String(Self.remoteMeshTimestampMs)]
            ],
            content: "impostor payload"
        ).sign(with: identity.schnorrSigningKey())
        let genuine = try makeRemoteEvent(content: "the real message")

        fixture.service.handleRendezvousEvent(forged)
        fixture.service.handleRendezvousEvent(genuine)

        #expect(fixture.injected.map(\.messageID) == [forged.id, genuine.id])
    }

    @Test func oldFormatMeshTagAlsoUsesAuthenticatedEventID() throws {
        // A 2-element `m` tag from an old sender is just as unauthenticated as
        // the current coordinates; the signed event ID remains authoritative.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let identity = try NostrIdentity.generate()
        let legacy = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: [["r", Self.cell], ["m", UUID().uuidString]],
            content: "legacy copy"
        ).sign(with: identity.schnorrSigningKey())

        fixture.service.handleRendezvousEvent(legacy)

        #expect(fixture.injected.map(\.messageID) == [legacy.id])
    }

    @Test func duplicateSubscriptionEventInjectsOnce() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        fixture.service.handleRendezvousEvent(event)
        fixture.service.handleRendezvousEvent(event)
        fixture.fireScheduledTimers()

        #expect(fixture.injected.count == 1)
        #expect(fixture.broadcasts.count == 1)
    }

    @Test func presenceCountsParticipantWithoutInjection() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()

        fixture.service.handleRendezvousEvent(try makePresenceEvent())

        #expect(fixture.injected.isEmpty)
        #expect(fixture.service.bridgedPeerCount == 1)
    }

    @Test func participantStateIsCappedUnderRotatingKeyFlood() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()

        for _ in 0..<(BridgeService.Limits.maxParticipants + 20) {
            fixture.service.handleRendezvousEvent(try makePresenceEvent())
        }

        #expect(fixture.service.bridgedPeerCount == BridgeService.Limits.maxParticipants)
        #expect(fixture.service.bridgedParticipants.count == BridgeService.Limits.maxParticipants)
    }

    @Test func relayIngressRateLimitsOneSigningKey() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let identity = try NostrIdentity.generate()

        for index in 0..<(BridgeService.Limits.inboundEventsPerMinutePerSigner + 10) {
            fixture.service.handleRendezvousEvent(try makeRemoteEvent(
                content: "rate \(index)",
                meshTimestampMs: Self.remoteMeshTimestampMs + UInt64(index),
                identity: identity
            ))
        }

        #expect(fixture.injected.count == BridgeService.Limits.inboundEventsPerMinutePerSigner)
    }

    @Test func invalidIngressCannotTriggerUnboundedSignatureVerification() throws {
        var verificationCount = 0
        let fixture = Fixture(enabled: true) { _ in
            verificationCount += 1
            return false
        }
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        for _ in 0..<(BridgeService.Limits.signatureVerificationAttemptsPerMinute + 20) {
            fixture.service.handleRendezvousEvent(event)
        }

        #expect(verificationCount == BridgeService.Limits.signatureVerificationAttemptsPerMinute)
        fixture.advance(61)
        fixture.service.handleRendezvousEvent(event)
        #expect(verificationCount == BridgeService.Limits.signatureVerificationAttemptsPerMinute + 1)
    }

    @Test func staleParticipantsAgeOutOfTheCount() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.service.handleRendezvousEvent(try makePresenceEvent())
        #expect(fixture.service.bridgedPeerCount == 1)

        fixture.advance(BridgeService.Limits.participantFreshnessSeconds + 1)
        fixture.service.publishPresence() // any activity recomputes via prune path
        fixture.fireScheduledTimers()

        #expect(fixture.service.bridgedPeerCount == 0)
    }

    @Test func staleEventIsRejected() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()
        fixture.advance(BridgeService.Limits.maxEventAgeSeconds + 60)

        fixture.service.handleRendezvousEvent(event)

        #expect(fixture.injected.isEmpty)
    }

    // MARK: - Downlink budget

    @Test func downlinkRespectsPerMinuteBudgetAndDrainsLater() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()

        for _ in 0..<(BridgeService.Limits.downlinkEventsPerMinute + 5) {
            fixture.service.handleRendezvousEvent(try makeRemoteEvent())
        }
        fixture.fireScheduledTimers() // jitter holdoff elapses

        #expect(fixture.broadcasts.count == BridgeService.Limits.downlinkEventsPerMinute)
        // Window frees: the re-armed timer drains the backlog.
        fixture.advance(61)
        fixture.fireScheduledTimers()
        #expect(fixture.broadcasts.count == BridgeService.Limits.downlinkEventsPerMinute + 5)
    }

    // MARK: - Mesh carrier ingress (receiver role)

    @Test func fromBridgeBroadcastInjectsForMeshOnlyReceiver() throws {
        // Reception is not gated on the toggle: passive radio.
        let fixture = Fixture(enabled: false)
        let event = try makeRemoteEvent()

        fixture.service.handleMeshCarrier(
            try carrier(event, direction: .fromBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: false
        )

        #expect(fixture.injected.count == 1)
        #expect(fixture.service.bridgedPeerCount == 1)
    }

    @Test func fromBridgeBroadcastDedupsAcrossMeshPaths() throws {
        let fixture = Fixture(enabled: false)
        let event = try makeRemoteEvent()
        let packet = try carrier(event, direction: .fromBridge)
        let peer = PeerID(str: "aabbccdd00112233")

        fixture.service.handleMeshCarrier(packet, from: peer, directedToUs: false)
        fixture.service.handleMeshCarrier(packet, from: peer, directedToUs: false)

        #expect(fixture.injected.count == 1)
    }

    @Test func meshCarriedEventIsNeverRebroadcast() throws {
        // Loop rule 1: a second gateway hearing a fromBridge broadcast must
        // not downlink the same event when its own subscription delivers it.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        fixture.service.handleMeshCarrier(
            try carrier(event, direction: .fromBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: false
        )
        fixture.service.handleRendezvousEvent(event)
        fixture.fireScheduledTimers()

        #expect(fixture.broadcasts.isEmpty)
        #expect(fixture.injected.count == 1)
    }

    @Test func directedFromBridgeIsMalformedAndDropped() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()

        fixture.service.handleMeshCarrier(
            try carrier(makeRemoteEvent(), direction: .fromBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: true
        )

        #expect(fixture.injected.isEmpty)
    }

    @Test func tamperedCarrierEventIsRejected() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()
        let dict: [String: Any] = [
            "id": event.id,
            "pubkey": event.pubkey,
            "created_at": event.created_at,
            "kind": event.kind,
            "tags": event.tags,
            "content": event.content + " (tampered)",
            "sig": event.sig ?? ""
        ]
        let forged = try NostrEvent(from: dict)

        fixture.service.handleMeshCarrier(
            try carrier(forged, direction: .fromBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: false
        )

        #expect(fixture.injected.isEmpty)
    }

    // MARK: - Uplink deposits (gateway role)

    @Test func validDepositIsPublishedWhenRelaysUp() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        fixture.service.handleMeshCarrier(
            try carrier(event, direction: .toBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: true
        )

        #expect(fixture.published.contains { $0.event.id == event.id })
        // Deposits never inject: the depositor's radio broadcast already
        // carried the message to this island.
        #expect(fixture.injected.isEmpty)
    }

    @Test func depositQueuesWhileRelaysDownAndFlushesOnReconnect() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.relaysConnected = false
        let event = try makeRemoteEvent()

        fixture.service.handleMeshCarrier(
            try carrier(event, direction: .toBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: true
        )
        #expect(fixture.publishedMessages.isEmpty)
        #expect(fixture.service.queuedUplinks.count == 1)

        fixture.relaysConnected = true
        fixture.service.flushQueuedUplinks()
        #expect(fixture.published.contains { $0.event.id == event.id })
    }

    @Test func depositRequiresBridgeToggle() throws {
        let fixture = Fixture(enabled: false)

        fixture.service.handleMeshCarrier(
            try carrier(makeRemoteEvent(), direction: .toBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: true
        )

        #expect(fixture.publishedMessages.isEmpty)
        #expect(fixture.service.queuedUplinks.isEmpty)
    }

    @Test func depositRateLimitBoundsPerDepositor() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let depositor = PeerID(str: "aabbccdd00112233")

        for _ in 0..<(BridgeService.Limits.uplinkEventsPerMinutePerDepositor + 4) {
            fixture.service.handleMeshCarrier(
                try carrier(makeRemoteEvent(), direction: .toBridge),
                from: depositor,
                directedToUs: true
            )
        }

        #expect(fixture.publishedMessages.count == BridgeService.Limits.uplinkEventsPerMinutePerDepositor)
    }

    @Test func depositedEventIsNeverDownlinkedBack() throws {
        // Loop rule 2: our own relay subscription redelivering an event we
        // uplinked must not burn airtime broadcasting it back.
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        let event = try makeRemoteEvent()

        fixture.service.handleMeshCarrier(
            try carrier(event, direction: .toBridge),
            from: PeerID(str: "aabbccdd00112233"),
            directedToUs: true
        )
        fixture.service.handleRendezvousEvent(event)
        fixture.fireScheduledTimers()

        #expect(fixture.broadcasts.isEmpty)
    }

    @Test func resetForPanicClearsNearbyOnlyAndRadioAliases() throws {
        let fixture = Fixture(enabled: true)
        fixture.service.refreshRendezvous()
        fixture.service.nearbyOnly = true

        let radioHint = MeshMessageIdentity.stableID(
            senderIDHex: "0011223344556677",
            timestampMs: 1_700_000_000_000,
            content: "bridged message"
        )
        let event = try makeRemoteEvent(
            content: "bridged message",
            meshSenderID: "0011223344556677",
            meshTimestampMs: 1_700_000_000_000
        )
        fixture.service.handleRendezvousEvent(event)
        #expect(fixture.injected.count == 1)

        var removedIDs: [String] = []
        fixture.service.removeInjectedInbound = { removedIDs.append($0) }

        fixture.service.resetForPanic()

        #expect(!fixture.service.isEnabled)
        #expect(!fixture.service.nearbyOnly)

        // Radio alias table was cleared by panic wipe, so a post-panic radio
        // message with the old hint must not try to remove pre-panic rows.
        fixture.service.handleAuthenticatedRadioMessage(messageID: radioHint, radioCopyTag: nil)
        #expect(removedIDs.isEmpty)
    }

    @Test func resolveCellLowercasesAdvertisedGeohashAndRejectsInvalidOwnCell() {
        let fixture = Fixture(enabled: false)
        fixture.locationCell = "!!!"
        fixture.meshAdvertisedCell = "9"
        fixture.service.setEnabled(true)
        #expect(fixture.openedSubscriptions.isEmpty)

        fixture.meshAdvertisedCell = "9q8yy\u{212A}"
        fixture.service.refreshRendezvous()
        #expect(fixture.openedSubscriptions.isEmpty)

        fixture.meshAdvertisedCell = "9Q8YYK"
        fixture.service.refreshRendezvous()

        #expect(fixture.openedSubscriptions.count == 1)
        let cells = fixture.openedSubscriptions[0]
        #expect(cells.first == "9q8yyk")
        #expect(cells.allSatisfy { $0 == $0.lowercased() })
        #expect(fixture.published.allSatisfy { $0.cell == "9q8yyk" })
    }
}
