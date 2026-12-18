//
// ChatViewModelBootstrapperTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreLocation
import Foundation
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

    @Test func enclosingSingleCharacterGeohashIsNotOutsideRegionalChannelsOrBadgedTeleported() async throws {
        let keychain = MockKeychain()
        let locationSuite = "ChatViewModelBootstrapperTests.\(UUID().uuidString)"
        let locationStorage = UserDefaults(suiteName: locationSuite) ?? .standard
        locationStorage.removePersistentDomain(forName: locationSuite)
        let locationManager = LocationChannelManager(
            storage: locationStorage,
            locationManager: StubAuthorizedLocationManager(),
            geocoder: NoopLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: locationManager,
            userDefaults: locationStorage,
            panicMediaWipe: {}
        )
        await drainMainQueue()

        let authorized = await TestHelpers.waitUntil(
            { locationManager.permissionState == .authorized },
            timeout: TestConstants.settleTimeout
        )
        #expect(authorized)

        locationManager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 57.64911, longitude: 10.40744)]
        )
        let hasRegional = await TestHelpers.waitUntil(
            { locationManager.availableChannels.contains(where: { $0.geohash == "u4" }) },
            timeout: TestConstants.settleTimeout
        )
        #expect(hasRegional)

        #expect(!viewModel.isGeohashOutsideRegionalChannels("u"))
        #expect(!viewModel.isGeohashOutsideRegionalChannels("u4p"))
        #expect(viewModel.isGeohashOutsideRegionalChannels("s"))
        #expect(viewModel.isGeohashOutsideRegionalChannels("u4pruydqq"))

        let channelU = GeohashChannel(level: .region, geohash: "u")
        let selfKey = try viewModel.idBridge.deriveIdentity(forGeohash: "u").publicKeyHex.lowercased()
        locationManager.markTeleported(for: "u", true)
        locationManager.select(.location(channelU))
        let settled = await TestHelpers.waitUntil(
            { viewModel.activeChannel == .location(channelU) && !locationManager.teleported },
            timeout: TestConstants.settleTimeout
        )
        #expect(settled)
        await drainMainQueue()
        #expect(!viewModel.teleportedGeo.contains(selfKey))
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

    private func drainMainQueue() async {
        for _ in 0..<4 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

private final class StubAuthorizedLocationManager: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus = .authorizedAlways
    func requestWhenInUseAuthorization() {}
    func requestLocation() {}
    func startUpdatingLocation() {}
    func stopUpdatingLocation() {}
}

private final class NoopLocationGeocoder: LocationStateGeocoding {
    func cancelGeocode() {}
    func reverseGeocodeLocation(_ location: CLLocation, completionHandler: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void) {
        completionHandler(nil, nil)
    }
}
