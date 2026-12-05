//
// AppRuntimeLifecycleAndDeepLinkTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("AppRuntime Lifecycle, Deep Links & Push Seen-ID Tests")
@MainActor
struct AppRuntimeLifecycleAndDeepLinkTests {

    private func makeLocationManager() -> LocationChannelManager {
        let suiteName = "runtime-dl-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        return LocationChannelManager(storage: storage)
    }

    private func makeDeps(
        locationManager: LocationChannelManager,
        torEnforced: Bool = true,
        userTorEnabled: Bool = true,
        torAutoStartAllowed: Bool = true,
        nostrConnected: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher(),
        clearedThreads: Box<[Set<String>]> = Box([]),
        crewInvites: Box<[(Data, String?, String)]> = Box([]),
        refreshPushCalls: Box<Int> = Box(0),
        syncCashuCalls: Box<Int> = Box(0)
    ) -> AppRuntimeDependencies {
        var deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: {},
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {},
            startGeohashPresence: {},
            activationAllowedPublisher: { Just(true).eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { nostrConnected },
            torEnforced: { torEnforced },
            torIsAutoStartAllowed: { torAutoStartAllowed },
            performMediaMaintenance: {},
            clearDeliveredNotifications: { threads in
                clearedThreads.withLock { $0.append(threads) }
            },
            activationAllowed: { true },
            userTorEnabled: { userTorEnabled },
            disconnectNostrRelays: {},
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            configurePushExtensionSyncProviders: { _, _, _ in },
            refreshPushRegistrationIfNeeded: {
                refreshPushCalls.withLock { $0 += 1 }
            },
            addCrewInviteFavorite: { noise, npub, nick in
                crewInvites.withLock { $0.append((noise, npub, nick)) }
            },
            hasLinkedDevices: { false },
            syncPendingCashuWithMints: {
                syncCashuCalls.withLock { $0 += 1 }
            },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in true }
        )
        deps.shouldRequestNotificationsAtStart = { false }
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}
        return deps
    }

    @Test("handleOpenURL teleports valid geohash links, ignores invalid ones, and handles signed crew invite links")
    func handleOpenURLGeohashAndCrewInvite() async throws {
        let locationManager = makeLocationManager()
        let clearedThreads = Box<[Set<String>]>([])
        let crewInvites = Box<[(Data, String?, String)]>([])

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: locationManager,
                clearedThreads: clearedThreads,
                crewInvites: crewInvites
            )
        )

        // Valid geohash deep link ends private chat, teleports, and clears thread notifications.
        runtime.chatViewModel.selectedPrivateChatPeer = PeerID(str: "0123456789abcdef")
        runtime.handleOpenURL(URL(string: "bitchat://geohash/U4PRU")!)
        #expect(runtime.chatViewModel.selectedPrivateChatPeer == nil)
        let expectedChannel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pru"))
        let teleported = await TestHelpers.waitUntil(
            { locationManager.selectedChannel == expectedChannel },
            timeout: TestConstants.longTimeout
        )
        #expect(teleported)
        #expect(clearedThreads.withLock { $0 }.contains([NotificationService.geohashThreadID(for: "u4pru")]))

        // Invalid geohash link is ignored.
        let countBefore = clearedThreads.withLock { $0.count }
        runtime.handleOpenURL(URL(string: "bitchat://geohash/not-valid-!!!")!)
        #expect(clearedThreads.withLock { $0.count } == countBefore)

        // Signed crew invite deep link records favorite and posts system notice.
        let inviter = try NostrIdentity.generate()
        let inviterNoise = Data((1...32).map(UInt8.init))
        let inviterSigning = Data((33...64).map(UInt8.init))
        let member = GroupMember(
            fingerprint: inviterNoise.sha256Fingerprint(),
            signingKey: inviterSigning,
            nickname: "Alice",
            nostrPubkeyHex: inviter.publicKeyHex
        )
        let group = BitchatGroup(
            groupID: Data(repeating: 0x42, count: 16),
            name: "Summit",
            epoch: 1,
            members: [member],
            creatorFingerprint: member.fingerprint,
            crewModeEnabled: true
        )
        let invite = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: "Alice",
            inviterNoisePublicKey: inviterNoise,
            inviterSigningPublicKey: inviterSigning,
            inviterNostrIdentity: inviter
        ))
        let crewURL = try #require(invite.universalURL)
        runtime.handleOpenURL(crewURL)
        let recorded = crewInvites.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded[0].0 == inviterNoise)
        #expect(recorded[0].1 == inviter.npub)
        #expect(recorded[0].2 == "Alice")
    }

    private func crewLinkURL(noiseKey: Data, nickname: String, nostr: NostrIdentity) throws -> URL {
        let member = GroupMember(
            fingerprint: noiseKey.sha256Fingerprint(),
            signingKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            nickname: nickname
        )
        let group = BitchatGroup(
            groupID: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            name: "crew",
            epoch: 1,
            members: [member],
            creatorFingerprint: member.fingerprint,
            crewModeEnabled: true
        )
        let invite = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: nickname,
            inviterNoisePublicKey: noiseKey,
            inviterSigningPublicKey: member.signingKey,
            inviterNostrIdentity: nostr
        ))
        return try #require(invite.universalURL)
    }

    @Test("A crew link that pairs a favorite's Noise key with another npub adds nothing")
    func crewLinkFromAnotherNpubKeepsFavoriteNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let crewInvites = Box<[(Data, String?, String)]>([])
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(locationManager: makeLocationManager(), crewInvites: crewInvites)
            )
            let favorites = FavoritesPersistenceService.shared
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let bobNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            favorites.addFavorite(peerNoisePublicKey: bobNoise, peerNostrPublicKey: bob.npub, peerNickname: "Bob")
            favorites.updatePeerFavoritedUs(peerNoisePublicKey: bobNoise, favorited: true)
            defer {
                favorites.updatePeerFavoritedUs(peerNoisePublicKey: bobNoise, favorited: false)
                favorites.removeFavorite(peerNoisePublicKey: bobNoise)
            }

            runtime.handleOpenURL(try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: dave))
            #expect(crewInvites.withLock { $0 }.isEmpty)

            // Control: Bob's own crew link still adds him.
            runtime.handleOpenURL(try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: bob))
            let recorded = crewInvites.withLock { $0 }
            #expect(recorded.count == 1)
            #expect(recorded.first?.1 == bob.npub)
        }
    }

    @Test("A crew link with another npub adds nothing for a group member with a verified npub")
    func crewLinkFromAnotherNpubKeepsVerifiedGroupBinding() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let crewInvites = Box<[(Data, String?, String)]>([])
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(locationManager: makeLocationManager(), crewInvites: crewInvites)
            )
            let groupStore = runtime.chatViewModel.groupStore
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let bobNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let bobSigning = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let me = GroupMember(
                fingerprint: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.sha256Fingerprint(),
                signingKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                nickname: "me"
            )
            let bobMember = GroupMember(fingerprint: bobNoise.sha256Fingerprint(), signingKey: bobSigning, nickname: "Bob")
            let group = BitchatGroup(
                groupID: Data((0..<BitchatGroup.groupIDLength).map { _ in UInt8.random(in: 0...255) }),
                name: "team",
                epoch: 1,
                members: [me, bobMember],
                creatorFingerprint: me.fingerprint
            )
            #expect(groupStore.upsert(group, key: Data(repeating: 0x42, count: 32)))
            defer { groupStore.removeGroup(withID: group.groupID) }
            #expect(groupStore.recordVerifiedMemberNostrPubkey(
                groupID: group.groupID,
                memberFingerprint: bobMember.fingerprint,
                signingKey: bobSigning,
                nostrPubkeyHex: bob.publicKeyHex
            ))
            // Bob is not a favorite, so only the group binding knows his npub.
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise) == nil)

            runtime.handleOpenURL(try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: dave))
            #expect(crewInvites.withLock { $0 }.isEmpty)

            // Control: Bob's own crew link still adds him.
            runtime.handleOpenURL(try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: bob))
            #expect(crewInvites.withLock { $0 }.count == 1)
        }
    }

    @Test("AppRuntime start wires Tor status announcement, relay reconnect handling, and foreground Cashu/push refresh")
    func startRelayReconnectAndDidBecomeActive() async {
        let loc1 = makeLocationManager()
        let nostrSubject = CurrentValueSubject<Bool, Never>(false)
        let refreshPushCalls = Box<Int>(0)
        let syncCashuCalls = Box<Int>(0)

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: loc1,
                torEnforced: true,
                userTorEnabled: true,
                torAutoStartAllowed: true,
                nostrConnected: nostrSubject.eraseToAnyPublisher(),
                refreshPushCalls: refreshPushCalls,
                syncCashuCalls: syncCashuCalls
            )
        )

        runtime.chatViewModel.setPanicRecoveryBlocked(false)
        #expect(runtime.chatViewModel.networkActivationAllowed)
        #expect(!runtime.chatViewModel.torStatusAnnounced)
        runtime.start()
        // Starting twice is idempotent.
        runtime.start()
        #expect(runtime.chatViewModel.torStatusAnnounced)

        // Drive initial connect -> disconnect -> reconnect transitions.
        nostrSubject.send(true)
        nostrSubject.send(false)
        nostrSubject.send(true)

        // Foreground activation refreshes Cashu mint state and push registration.
        runtime.handleDidBecomeActiveNotification()
        let synced = await TestHelpers.waitUntil(
            { syncCashuCalls.withLock { $0 } >= 1 && refreshPushCalls.withLock { $0 } >= 2 },
            timeout: TestConstants.longTimeout
        )
        #expect(synced)

        // Dev-bypass Tor announcement branch on a fresh runtime.
        let loc2 = makeLocationManager()
        let runtimeBypass = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: loc2,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
        )
        runtimeBypass.chatViewModel.setPanicRecoveryBlocked(false)
        runtimeBypass.start()
        #expect(runtimeBypass.chatViewModel.torStatusAnnounced)
    }

    @Test("PushNotificationExtensionBridge.recordSeenEventIDs deduplicates and enforces ring-buffer cap")
    func pushSeenEventIDsRingBuffer() {
        let suiteName = "push-seen-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Empty inputs are ignored.
        PushNotificationExtensionBridge.recordSeenEventIDs(["", ""], in: defaults)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == nil)

        // Deduplicates IDs while preserving order.
        PushNotificationExtensionBridge.recordSeenEventIDs(["evt-1", "evt-2", "evt-1"], in: defaults)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == ["evt-1", "evt-2"])

        // Exceeding ring buffer cap (512) drops oldest entries and retains newest.
        let overflow = (0..<600).map { "id-\($0)" }
        PushNotificationExtensionBridge.recordSeenEventIDs(overflow, in: defaults)
        let stored = defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) ?? []
        #expect(stored.count <= 512)
        #expect(stored.count >= 256)
        #expect(stored.last == "id-599")
        #expect(!stored.contains("evt-1"))
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
