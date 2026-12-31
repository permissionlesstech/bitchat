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
import Tor
#if os(macOS)
import AppKit
#endif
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
        torIsReady: Bool = false,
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
            configurePushExtensionSyncProviders: { _, _, _, _ in },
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
        deps.torIsReady = { torIsReady }
        deps.torIsReadyOrStarting = { torIsReady }
        deps.setTorAppForeground = { _ in }
        deps.connectNostrRelays = {}
        deps.recoverFailedNostrRelays = {}
        deps.isNostrDMRelayConnected = { false }
        deps.notificationCenter = NotificationCenter()
        deps.shouldRequestNotificationsAtStart = { false }
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}
        #if os(macOS)
        deps.isMacApplicationActive = { false }
        #endif
        return deps
    }

    @Test("handleOpenURL teleports valid geohash links, ignores invalid ones, and holds signed crew invite links for Add")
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

        // 1-character geohash deep links (precision-1 globe cells) also teleport cleanly.
        runtime.handleOpenURL(URL(string: "bitchat://geohash/U")!)
        let expectedSingleCharChannel = ChannelID.location(GeohashChannel(level: .region, geohash: "u"))
        let teleportedSingleChar = await TestHelpers.waitUntil(
            { locationManager.selectedChannel == expectedSingleCharChannel },
            timeout: TestConstants.longTimeout
        )
        #expect(teleportedSingleChar)
        #expect(clearedThreads.withLock { $0 }.contains([NotificationService.geohashThreadID(for: "u")]))

        // Invalid geohash link is ignored.
        let countBefore = clearedThreads.withLock { $0.count }
        runtime.handleOpenURL(URL(string: "bitchat://geohash/not-valid-!!!")!)
        #expect(clearedThreads.withLock { $0.count } == countBefore)

        // Signed crew invite link.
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
        // Both link forms only wait for the Add Friend sheet.
        for url in [try #require(invite.universalURL), try #require(invite.customSchemeURL)] {
            runtime.handleOpenURL(url)
            #expect(crewInvites.withLock { $0 }.isEmpty)
            let confirmation = try #require(runtime.appChromeModel.beginPendingFriendInviteConfirmation())
            #expect(confirmation.link == url.absoluteString)
            runtime.appChromeModel.endFriendInviteConfirmation(confirmation.id)
        }

        // The sheet's Add button records the favorite.
        let crewURL = try #require(invite.universalURL)
        #expect(runtime.appChromeModel.acceptFriendInvite(from: crewURL.absoluteString) == .success(PeerID(hexData: inviterNoise)))
        let recorded = crewInvites.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded[0].0 == inviterNoise)
        #expect(recorded[0].1 == inviter.npub)
        #expect(recorded[0].2 == "Alice")
    }

    private func crewLinkURL(noiseKey: Data, signingKey: Data? = nil, nickname: String, nostr: NostrIdentity) throws -> URL {
        let member = GroupMember(
            fingerprint: noiseKey.sha256Fingerprint(),
            signingKey: signingKey ?? Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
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

            let spoofedURL = try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: dave)
            runtime.handleOpenURL(spoofedURL)
            #expect(crewInvites.withLock { $0 }.isEmpty)
            _ = runtime.appChromeModel.acceptFriendInvite(from: spoofedURL.absoluteString)
            #expect(crewInvites.withLock { $0 }.isEmpty)

            // Control: Bob's own crew link still adds him after confirmation.
            let bobURL = try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: bob)
            runtime.handleOpenURL(bobURL)
            #expect(runtime.appChromeModel.pendingFriendInvite?.link == bobURL.absoluteString)
            _ = runtime.appChromeModel.acceptFriendInvite(from: bobURL.absoluteString)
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
            groupStore.markLocallyParticipated(groupID: group.groupID)
            runtime.chatViewModel.identityManager.upsertCryptographicIdentity(
                fingerprint: bobMember.fingerprint,
                noisePublicKey: bobNoise,
                signingPublicKey: bobSigning,
                claimedNickname: "Bob"
            )
            #expect(groupStore.recordVerifiedMemberNostrPubkey(
                groupID: group.groupID,
                memberFingerprint: bobMember.fingerprint,
                signingKey: bobSigning,
                nostrPubkeyHex: bob.publicKeyHex
            ))
            // Bob is not a favorite, so only the group binding knows his npub.
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise) == nil)

            let spoofedURL = try crewLinkURL(noiseKey: bobNoise, nickname: "Bob", nostr: dave)
            runtime.handleOpenURL(spoofedURL)
            _ = runtime.appChromeModel.acceptFriendInvite(from: spoofedURL.absoluteString)
            #expect(crewInvites.withLock { $0 }.isEmpty)

            // Control: Bob's own crew link still adds him after confirmation.
            let bobURL = try crewLinkURL(noiseKey: bobNoise, signingKey: bobSigning, nickname: "Bob", nostr: bob)
            runtime.handleOpenURL(bobURL)
            _ = runtime.appChromeModel.acceptFriendInvite(from: bobURL.absoluteString)
            #expect(crewInvites.withLock { $0 }.count == 1)
        }
    }

    @Test("handleOpenURL ignores share, friend invite, crew invite, and geohash deep links while panic recovery is blocked")
    func handleOpenURLBlockedDuringPanicRecovery() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let locSuite = "runtime-dl-panic-\(UUID().uuidString)"
            let locDefaults = try #require(UserDefaults(suiteName: locSuite))
            locDefaults.removePersistentDomain(forName: locSuite)
            defer { locDefaults.removePersistentDomain(forName: locSuite) }
            let locationManager = LocationChannelManager(storage: locDefaults)

            let shareSuite = "runtime-dl-share-\(UUID().uuidString)"
            let shareDefaults = try #require(UserDefaults(suiteName: shareSuite))
            shareDefaults.removePersistentDomain(forName: shareSuite)
            defer { shareDefaults.removePersistentDomain(forName: shareSuite) }
            let sharedStore = SharedContentStore(
                defaults: shareDefaults,
                keyStore: InMemorySharedContentKeyStore(scope: "runtime-dl-\(UUID().uuidString)")
            )
            let stagedPayload = SharedContentPayload.text("pending share")
            try sharedStore.stage(stagedPayload)

            let runtimeSuite = "runtime-dl-ud-\(UUID().uuidString)"
            let runtimeDefaults = try #require(UserDefaults(suiteName: runtimeSuite))
            runtimeDefaults.removePersistentDomain(forName: runtimeSuite)
            defer { runtimeDefaults.removePersistentDomain(forName: runtimeSuite) }

            let clearedThreads = Box<[Set<String>]>([])
            let crewInvites = Box<[(Data, String?, String)]>([])
            let transport = MockTransport()

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                sharedContentStore: sharedStore,
                dependencies: makeDeps(
                    locationManager: locationManager,
                    clearedThreads: clearedThreads,
                    crewInvites: crewInvites
                ),
                transport: transport,
                userDefaults: runtimeDefaults
            )

            let friendNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let friendSigning = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let friendNostr = try NostrIdentity.generate()
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: friendNoise)
            }
            let friendInvite = try #require(FriendInvite.makeSigned(
                nickname: "RemoteBob",
                noisePublicKey: friendNoise,
                signingPublicKey: friendSigning,
                nostrIdentity: friendNostr
            ))
            let friendURL = try #require(friendInvite.deepLinkURL)

            let crewNostr = try NostrIdentity.generate()
            let crewNoise = Data((1...32).map(UInt8.init))
            let crewSigning = Data((33...64).map(UInt8.init))
            let crewMember = GroupMember(
                fingerprint: crewNoise.sha256Fingerprint(),
                signingKey: crewSigning,
                nickname: "Alice",
                nostrPubkeyHex: crewNostr.publicKeyHex
            )
            let crewGroup = BitchatGroup(
                groupID: Data(repeating: 0x43, count: 16),
                name: "Ridge",
                epoch: 1,
                members: [crewMember],
                creatorFingerprint: crewMember.fingerprint,
                crewModeEnabled: true
            )
            let crewInvite = try #require(CrewInvite.makeSigned(
                group: crewGroup,
                inviterNickname: "Alice",
                inviterNoisePublicKey: crewNoise,
                inviterSigningPublicKey: crewSigning,
                inviterNostrIdentity: crewNostr
            ))
            let crewURL = try #require(crewInvite.universalURL)

            let initialPeer = PeerID(str: "0123456789abcdef")
            runtime.chatViewModel.selectedPrivateChatPeer = initialPeer
            let initialDismissToken = runtime.appChromeModel.dismissWalkieTalkieToken
            let initialPlaceModeToken = runtime.appChromeModel.requestPlaceChatModeToken

            runtime.chatViewModel.setPanicRecoveryBlocked(true)
            #expect(!runtime.chatViewModel.networkActivationAllowed)

            // Every deep-link / universal-link route must fail closed while panic recovery is blocked.
            runtime.handleOpenURL(URL(string: "bitchat://share")!)
            #expect(runtime.environmentModels.sharedContentImportModel.offer == nil)

            runtime.handleOpenURL(friendURL)
            #expect(runtime.appChromeModel.pendingFriendInvite == nil)
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: friendNoise) == nil)
            #expect(runtime.chatViewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: friendNoise) == nil)
            #expect(runtime.chatViewModel.nostrKeyMapping[friendInvite.stablePeerID] == nil)
            #expect(runtime.chatViewModel.selectedPrivateChatPeer == initialPeer)

            runtime.handleOpenURL(crewURL)
            #expect(runtime.appChromeModel.pendingFriendInvite == nil)
            #expect(crewInvites.withLock { $0 }.isEmpty)
            #expect(runtime.conversations.conversationsByID[.mesh]?.messages.isEmpty ?? true)

            let clearedCountBefore = clearedThreads.withLock { $0.count }
            runtime.handleOpenURL(URL(string: "bitchat://geohash/U4PRU")!)
            #expect(runtime.chatViewModel.selectedPrivateChatPeer == initialPeer)
            #expect(locationManager.selectedChannel == .mesh)
            #expect(clearedThreads.withLock { $0.count } == clearedCountBefore)
            #expect(runtime.appChromeModel.dismissWalkieTalkieToken == initialDismissToken)
            #expect(runtime.appChromeModel.requestPlaceChatModeToken == initialPlaceModeToken)

            // Once unblocked, deep links resume normal handling.
            runtime.chatViewModel.setPanicRecoveryBlocked(false)
            #expect(runtime.chatViewModel.networkActivationAllowed)

            runtime.handleOpenURL(URL(string: "bitchat://share")!)
            #expect(runtime.environmentModels.sharedContentImportModel.offer?.payload == stagedPayload)

            runtime.handleOpenURL(crewURL)
            #expect(runtime.appChromeModel.pendingFriendInvite?.link == crewURL.absoluteString)
            #expect(runtime.appChromeModel.acceptFriendInvite(from: crewURL.absoluteString) == .success(PeerID(hexData: crewNoise)))
            #expect(crewInvites.withLock { $0 }.count == 1)

            runtime.handleOpenURL(friendURL)
            #expect(runtime.appChromeModel.pendingFriendInvite?.link == friendURL.absoluteString)
            #expect(runtime.appChromeModel.acceptFriendInvite(from: friendURL.absoluteString) == .success(friendInvite.stablePeerID))
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: friendNoise) != nil)
            #expect(runtime.chatViewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: friendNoise) == friendNostr.publicKeyHex)
            #expect(runtime.chatViewModel.nostrKeyMapping[friendInvite.stablePeerID] == friendNostr.publicKeyHex)
            #expect(runtime.chatViewModel.selectedPrivateChatPeer == friendInvite.stablePeerID)

            runtime.handleOpenURL(URL(string: "bitchat://geohash/U4PRU")!)
            #expect(runtime.chatViewModel.selectedPrivateChatPeer == nil)
            let expectedChannel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pru"))
            let teleported = await TestHelpers.waitUntil(
                { locationManager.selectedChannel == expectedChannel },
                timeout: TestConstants.longTimeout
            )
            #expect(teleported)
            #expect(clearedThreads.withLock { $0 }.contains([NotificationService.geohashThreadID(for: "u4pru")]))
        }
    }

    @Test("AppRuntime start wires Tor status announcement, relay reconnect handling, and foreground Cashu/push refresh")
    func startRelayReconnectAndDidBecomeActive() async throws {
        let suite1 = "runtime-start-1-\(UUID().uuidString)"
        let defaults1 = try #require(UserDefaults(suiteName: suite1))
        defer { defaults1.removePersistentDomain(forName: suite1) }
        let loc1 = LocationChannelManager(storage: defaults1)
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
            ),
            transport: MockTransport(),
            userDefaults: defaults1
        )

        runtime.chatViewModel.setPanicRecoveryBlocked(false)
        #expect(runtime.chatViewModel.networkActivationAllowed)
        #expect(runtime.chatViewModel.torPendingActivity == nil)
        runtime.start()
        // Starting twice is idempotent.
        runtime.start()
        #expect(runtime.chatViewModel.torPendingActivity == .starting)

        // Drive initial connect -> disconnect -> reconnect transitions.
        nostrSubject.send(true)
        nostrSubject.send(false)
        nostrSubject.send(true)

        // Foreground activation refreshes Cashu mint state and push registration.
        runtime.handleDidBecomeActiveNotification()
        let synced = await TestHelpers.waitUntil(
            { syncCashuCalls.withLock { $0 } >= 1 && refreshPushCalls.withLock { $0 } >= 2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(synced)

        // Dev-bypass Tor announcement branch on a fresh runtime.
        let suite2 = "runtime-start-2-\(UUID().uuidString)"
        let defaults2 = try #require(UserDefaults(suiteName: suite2))
        defer { defaults2.removePersistentDomain(forName: suite2) }
        let loc2 = LocationChannelManager(storage: defaults2)
        let runtimeBypass = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: loc2,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            ),
            transport: MockTransport(),
            userDefaults: defaults2
        )
        runtimeBypass.chatViewModel.setPanicRecoveryBlocked(false)
        runtimeBypass.start()
        #expect(runtimeBypass.chatViewModel.torPendingActivity == nil)
        #expect(runtimeBypass.chatViewModel.torTransientStatus == nil)
    }

    @Test("Closing network activation or posting TorDidStop clears pending and visible transient Tor banners")
    func activationGateClosingAndTorDidStopClearTransientBanner() async {
        let loc = makeLocationManager()
        let center = NotificationCenter()
        let activationSubject = CurrentValueSubject<Bool, Never>(true)
        var deps = makeDeps(
            locationManager: loc,
            torEnforced: true,
            userTorEnabled: true,
            torAutoStartAllowed: true,
            torIsReady: false
        )
        deps.notificationCenter = center
        deps.activationAllowed = { activationSubject.value }
        deps.activationAllowedPublisher = { activationSubject.eraseToAnyPublisher() }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        runtime.chatViewModel.setPanicRecoveryBlocked(false)
        runtime.chatViewModel.torTransientBannerDebounce = 0.05
        runtime.start()

        // Wait for the initial `.starting` banner to surface.
        let surfaced = await TestHelpers.waitUntil({ runtime.chatViewModel.torTransientStatus == .starting })
        #expect(surfaced)

        // Reachability drops -> activation gate closes -> transient banner clears immediately.
        activationSubject.send(false)
        let clearedOnGateClose = await TestHelpers.waitUntil({
            runtime.chatViewModel.torTransientStatus == nil && runtime.chatViewModel.torPendingActivity == nil
        })
        #expect(clearedOnGateClose)

        // Reopen activation and start a restart; verify `.TorDidStop` also clears an in-flight debounce.
        activationSubject.send(true)
        runtime.chatViewModel.handleTorWillRestart()
        #expect(runtime.chatViewModel.torPendingActivity == .restarting)
        center.post(name: .TorDidStop, object: nil)
        let clearedOnStop = await TestHelpers.waitUntil({
            runtime.chatViewModel.torPendingActivity == nil && runtime.chatViewModel.torTransientStatus == nil
        })
        #expect(clearedOnStop)
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(runtime.chatViewModel.torTransientStatus == nil)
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

    private struct PushWakeTestHarness {
        let runtime: AppRuntime
        let defaults: UserDefaults
        let suiteName: String
        let events: Box<[String]>
        let torForeground: Box<Bool>
        let activationAllowed: Box<Bool>
    }

    private func makePushWakeHarness(
        backgroundedAtLaunch: Bool = false,
        initialActivationAllowed: Bool = true,
        torEnforced: Bool = true,
        initialTorAutoStartAllowed: Bool = true,
        pushWakeupEnabled: Bool = true,
        torAwaitResult: Bool = true,
        onSleep: (@Sendable () async -> Void)? = nil,
        hasUnconfirmedGiftWraps: @escaping () -> Bool = { false }
    ) throws -> PushWakeTestHarness {
        let suiteName = "runtime-push-wake-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        PushWakeupSettings.setEnabled(pushWakeupEnabled, in: defaults)

        let events = Box<[String]>([])
        let torForeground = Box(true)
        let torReady = Box(false)
        let activationAllowed = Box(initialActivationAllowed)
        let torAutoStartAllowed = Box(initialTorAutoStartAllowed)

        let pushService = PushWakeupService(
            keychain: PreviewKeychainManager(),
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { activationAllowed.withLock { $0 } },
                isTorEnabled: { torEnforced },
                awaitTorReady: { false },
                isStealthMode: { false },
                performRequest: { _ in throw URLError(.notConnectedToInternet) },
                currentNostrIdentity: { nil },
                requestSystemPushRegistration: {},
                now: { Date() }
            )
        )

        var deps = makeDeps(
            locationManager: makeLocationManager(),
            torEnforced: torEnforced,
            userTorEnabled: torEnforced,
            torAutoStartAllowed: initialTorAutoStartAllowed
        )
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torIsAutoStartAllowed = { torAutoStartAllowed.withLock { $0 } }
        deps.startNetworkActivation = {
            events.withLock { $0.append("startNetworkActivation") }
            activationAllowed.withLock { $0 = true }
            torAutoStartAllowed.withLock { $0 = torEnforced }
        }
        deps.disconnectNostrRelays = {
            events.withLock { $0.append("disconnectNostrRelays") }
        }
        deps.connectNostrRelays = {
            events.withLock { $0.append("connectNostrRelays") }
        }
        deps.resetAllNostrConnections = {
            events.withLock { $0.append("resetAllNostrConnections") }
        }
        deps.rebuildTorURLSession = {
            events.withLock { $0.append("rebuildTorURLSession") }
        }
        deps.performPushBackgroundWakeFetch = { budget, work in
            await pushService.performBackgroundWakeFetch(budgetSeconds: budget, fetchAction: work)
        }
        deps.torIsReady = { torReady.withLock { $0 } }
        deps.setTorAppForeground = { isForeground in
            torForeground.withLock { $0 = isForeground }
            events.withLock { $0.append("setTorAppForeground(\(isForeground))") }
        }
        deps.torGoDormantOnBackground = {
            torReady.withLock { $0 = false }
            events.withLock { $0.append("torGoDormantOnBackground") }
        }
        deps.torEnsureRunningOnForeground = {
            events.withLock { $0.append("torEnsureRunningOnForeground") }
        }
        deps.torAwaitReady = { _ in
            let canStart = torForeground.withLock { $0 } && torAutoStartAllowed.withLock { $0 }
            let resolved = canStart && torAwaitResult
            events.withLock { $0.append("torAwaitReady(\(resolved))") }
            torReady.withLock { $0 = resolved }
            return resolved
        }
        deps.isApplicationBackgrounded = { backgroundedAtLaunch }
        deps.isPushWakeupEnabled = { pushWakeupEnabled }
        deps.hasUnconfirmedGiftWraps = hasUnconfirmedGiftWraps
        deps.pushWakeupSyncDurationSeconds = 0
        deps.sleepForPushWakeup = { _ in
            if let onSleep {
                await onSleep()
            }
        }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )

        return PushWakeTestHarness(
            runtime: runtime,
            defaults: defaults,
            suiteName: suiteName,
            events: events,
            torForeground: torForeground,
            activationAllowed: activationAllowed
        )
    }

    @Test("Warm background silent push wakes dormant Tor, rebuilds session, connects relays, and restores dormancy")
    func warmBackgroundSilentPushWakesTorAndRestoresDormancy() async throws {
        let harness = try makePushWakeHarness()
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        harness.runtime.chatViewModel.setAppActive(false)
        harness.torForeground.withLock { $0 = false }

        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .noData)
        #expect(harness.events.withLock { $0 } == [
            "setTorAppForeground(true)",
            "torEnsureRunningOnForeground",
            "torAwaitReady(true)",
            "rebuildTorURLSession",
            "resetAllNostrConnections",
            "disconnectNostrRelays",
            "setTorAppForeground(false)",
            "torGoDormantOnBackground"
        ])
        #expect(!harness.torForeground.withLock { $0 })
        #expect(harness.runtime.didEnterBackground)
        #expect(AppRuntime.resolveForegroundNostrReconnectAction(
            didEnterBackground: harness.runtime.didEnterBackground,
            activationAllowed: true,
            userTorEnabled: true,
            torAutoStartAllowed: true
        ) == .awaitTorAndReconnect)
    }

    @Test(
        "A silent push wake stays open while an ack waits for a relay, and ends before its limit",
        // The sync is one sleep. An ack that never gets an answer keeps the
        // wake open for at most 16 of its 18 seconds, in steps of 0.5 seconds.
        arguments: [(answeredAfterChecks: 3, sleeps: 4...4), (answeredAfterChecks: Int.max, sleeps: 5...33)]
    )
    func silentPushWakeWaitsForAcks(answeredAfterChecks: Int, sleeps: ClosedRange<Int>) async throws {
        let sleepCount = Box(0)
        let ackChecks = Box(0)
        let harness = try makePushWakeHarness(
            onSleep: { sleepCount.withLock { $0 += 1 } },
            hasUnconfirmedGiftWraps: { ackChecks.withLock { $0 += 1; return $0 <= answeredAfterChecks } }
        )
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }
        harness.runtime.chatViewModel.setAppActive(false)

        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .noData)
        #expect(sleeps.contains(sleepCount.withLock { $0 }))
        #expect(harness.events.withLock { $0 }.contains("disconnectNostrRelays"))
    }

    @Test("Warm background silent push fails without connecting relays when Tor readiness fails")
    func warmBackgroundSilentPushReturnsFailedWhenTorReadinessFails() async throws {
        let harness = try makePushWakeHarness(torAwaitResult: false)
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        harness.runtime.chatViewModel.setAppActive(false)
        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .failed)
        let recorded = harness.events.withLock { $0 }
        #expect(!recorded.contains("rebuildTorURLSession"))
        #expect(!recorded.contains("connectNostrRelays"))
        #expect(!recorded.contains("resetAllNostrConnections"))
        #expect(recorded.contains("setTorAppForeground(true)"))
        #expect(recorded.contains("torEnsureRunningOnForeground"))
        #expect(recorded.contains("setTorAppForeground(false)"))
        #expect(recorded.contains("torGoDormantOnBackground"))
    }

    @Test("Cold background launch seeds background posture, starts network activation on wake, and skips activation when push is disabled")
    func coldBackgroundLaunchWakeAndDisabledPushGuard() async throws {
        let harness = try makePushWakeHarness(
            backgroundedAtLaunch: true,
            initialActivationAllowed: false,
            initialTorAutoStartAllowed: false,
            pushWakeupEnabled: true
        )
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        #expect(!harness.runtime.chatViewModel.isAppActive)
        #expect(!harness.torForeground.withLock { $0 })
        #expect(harness.runtime.didEnterBackground)
        #expect(harness.events.withLock { $0 } == ["setTorAppForeground(false)"])

        harness.events.withLock { $0.removeAll() }
        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .noData)
        #expect(harness.activationAllowed.withLock { $0 })
        #expect(!harness.torForeground.withLock { $0 })
        #expect(harness.runtime.didEnterBackground)
        #expect(!harness.runtime.chatViewModel.isAppActive)
        #expect(harness.events.withLock { $0 } == [
            "startNetworkActivation",
            "setTorAppForeground(true)",
            "torEnsureRunningOnForeground",
            "torAwaitReady(true)",
            "rebuildTorURLSession",
            "resetAllNostrConnections",
            "disconnectNostrRelays",
            "setTorAppForeground(false)",
            "torGoDormantOnBackground"
        ])

        // Cold activation where performPushBackgroundWakeFetch exits before running
        // fetchAction still disconnects relays opened synchronously by startNetworkActivation().
        var preBailEvents: [String] = []
        var bailDeps = makeDeps(
            locationManager: makeLocationManager(),
            torEnforced: false,
            userTorEnabled: false,
            torAutoStartAllowed: false
        )
        bailDeps.activationAllowed = { false }
        bailDeps.startNetworkActivation = { preBailEvents.append("startNetworkActivation") }
        bailDeps.disconnectNostrRelays = { preBailEvents.append("disconnectNostrRelays") }
        bailDeps.performPushBackgroundWakeFetch = { _, _ in .noData }
        bailDeps.setTorAppForeground = { _ in }
        bailDeps.isApplicationBackgrounded = { true }
        bailDeps.isPushWakeupEnabled = { true }
        let bailRuntime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: bailDeps
        )
        #expect(await bailRuntime.handleSilentPushWakeup(userInfo: [:]) == .noData)
        #expect(preBailEvents == ["startNetworkActivation", "disconnectNostrRelays"])
        #expect(bailRuntime.didEnterBackground)

        // Disabled push / Stealth Mode must never trigger network activation on cold launch.
        let disabledHarness = try makePushWakeHarness(
            backgroundedAtLaunch: true,
            initialActivationAllowed: false,
            initialTorAutoStartAllowed: false,
            pushWakeupEnabled: false
        )
        defer { disabledHarness.defaults.removePersistentDomain(forName: disabledHarness.suiteName) }
        disabledHarness.events.withLock { $0.removeAll() }

        let disabledOutcome = await disabledHarness.runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(disabledOutcome == .noData)
        #expect(!disabledHarness.activationAllowed.withLock { $0 })
        #expect(disabledHarness.events.withLock { $0 }.isEmpty)
    }

    @Test("Overlapping background wakes hold a wake lease so Wake 1 exit does not drop Tor or relays under Wake 2")
    func overlappingBackgroundWakesPreserveTorAndRelaysUntilFinalExit() async throws {
        let sleepCallCount = Box(0)
        let wake1EnteredSleep = WakeAsyncGate()
        let releaseWake1 = WakeAsyncGate()
        let wake2EnteredSleep = WakeAsyncGate()
        let releaseWake2 = WakeAsyncGate()

        let harness = try makePushWakeHarness(onSleep: {
            let index = sleepCallCount.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                await wake1EnteredSleep.open()
                await releaseWake1.wait()
            } else {
                await wake2EnteredSleep.open()
                await releaseWake2.wait()
            }
        })
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        harness.runtime.chatViewModel.setAppActive(false)

        let runtime = harness.runtime
        let wake1 = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await wake1EnteredSleep.wait()

        let wake2 = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await wake2EnteredSleep.wait()

        // Both wakes share a single Tor wake & session rebuild; neither has torn down yet.
        let activeEvents = harness.events.withLock { $0 }
        #expect(activeEvents.filter { $0 == "setTorAppForeground(true)" }.count == 1)
        #expect(activeEvents.filter { $0 == "rebuildTorURLSession" }.count == 1)
        #expect(activeEvents.filter { $0 == "resetAllNostrConnections" }.count == 1)
        #expect(activeEvents.filter { $0 == "connectNostrRelays" }.count == 1)
        #expect(!activeEvents.contains("disconnectNostrRelays"))

        // Releasing Wake 1 while Wake 2 is still in flight leaves relays and Tor awake.
        await releaseWake1.open()
        let outcome1 = await wake1.value
        #expect(outcome1 == .noData)
        let midEvents = harness.events.withLock { $0 }
        #expect(!midEvents.contains("disconnectNostrRelays"))
        #expect(!midEvents.contains("torGoDormantOnBackground"))

        // Releasing Wake 2 drops lease count to 0 and tears down relays & Tor once.
        await releaseWake2.open()
        let outcome2 = await wake2.value
        #expect(outcome2 == .noData)
        let finalEvents = harness.events.withLock { $0 }
        #expect(finalEvents.filter { $0 == "disconnectNostrRelays" }.count == 1)
        #expect(finalEvents.filter { $0 == "torGoDormantOnBackground" }.count == 1)
        #expect(finalEvents.filter { $0 == "setTorAppForeground(false)" }.count == 1)
    }

    @Test("Foreground wakeup and background-to-foreground transition do not tear down active Tor or relays")
    func foregroundTransitionDuringWakePreservesConnections() async throws {
        let wakeEnteredSleep = WakeAsyncGate()
        let releaseWake = WakeAsyncGate()
        let harness = try makePushWakeHarness(onSleep: {
            await wakeEnteredSleep.open()
            await releaseWake.wait()
        })
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        // Background wake gets foregrounded before sync finishes -> defer leaves Tor & relays up.
        harness.runtime.chatViewModel.setAppActive(false)
        let runtime = harness.runtime
        let wakeTask = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await wakeEnteredSleep.wait()
        harness.runtime.chatViewModel.setAppActive(true)
        await releaseWake.open()
        #expect(await wakeTask.value == .noData)
        let afterForegroundedWake = harness.events.withLock { $0 }
        #expect(!afterForegroundedWake.contains("disconnectNostrRelays"))
        #expect(!afterForegroundedWake.contains("torGoDormantOnBackground"))

        // Pure foreground wakeup also preserves relays and Tor foreground state.
        let foregroundHarness = try makePushWakeHarness()
        defer { foregroundHarness.defaults.removePersistentDomain(forName: foregroundHarness.suiteName) }
        foregroundHarness.runtime.chatViewModel.setAppActive(true)
        let fgOutcome = await foregroundHarness.runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(fgOutcome == .noData)
        let fgEvents = foregroundHarness.events.withLock { $0 }
        #expect(fgEvents == ["connectNostrRelays"])
    }

    @Test("Closing network activation mid-Tor-await fails wake without rebuilding session or connecting relays")
    func activationClosedDuringTorAwaitFailsWithoutRelayConnect() async throws {
        let suiteName = "runtime-push-activation-closed-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        PushWakeupSettings.setEnabled(true, in: defaults)

        let events = Box<[String]>([])
        let activationAllowed = Box(true)
        let pushService = PushWakeupService(
            keychain: PreviewKeychainManager(),
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { activationAllowed.withLock { $0 } },
                isTorEnabled: { true },
                awaitTorReady: { false },
                isStealthMode: { false },
                performRequest: { _ in throw URLError(.notConnectedToInternet) },
                currentNostrIdentity: { nil },
                requestSystemPushRegistration: {},
                now: { Date() }
            )
        )

        var deps = makeDeps(locationManager: makeLocationManager(), torEnforced: true, userTorEnabled: true, torAutoStartAllowed: true)
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torIsAutoStartAllowed = { true }
        deps.disconnectNostrRelays = { events.withLock { $0.append("disconnectNostrRelays") } }
        deps.connectNostrRelays = { events.withLock { $0.append("connectNostrRelays") } }
        deps.resetAllNostrConnections = { events.withLock { $0.append("resetAllNostrConnections") } }
        deps.rebuildTorURLSession = { events.withLock { $0.append("rebuildTorURLSession") } }
        deps.performPushBackgroundWakeFetch = { budget, work in
            await pushService.performBackgroundWakeFetch(budgetSeconds: budget, fetchAction: work)
        }
        deps.torIsReady = { false }
        deps.setTorAppForeground = { flag in events.withLock { $0.append("setTorAppForeground(\(flag))") } }
        deps.torGoDormantOnBackground = { events.withLock { $0.append("torGoDormantOnBackground") } }
        deps.torEnsureRunningOnForeground = { events.withLock { $0.append("torEnsureRunningOnForeground") } }
        deps.torAwaitReady = { _ in
            // Network activation closes while Tor is waking (e.g., offline loss or policy revoke).
            activationAllowed.withLock { $0 = false }
            return true
        }
        deps.isApplicationBackgrounded = { true }
        deps.isPushWakeupEnabled = { true }
        deps.pushWakeupSyncDurationSeconds = 0
        deps.sleepForPushWakeup = { _ in }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )

        let outcome = await runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(outcome == .failed)
        #expect(pushService.lastWakeupAt == nil)
        let recorded = events.withLock { $0 }
        #expect(!recorded.contains("rebuildTorURLSession"))
        #expect(!recorded.contains("connectNostrRelays"))
        #expect(!recorded.contains("resetAllNostrConnections"))
        #expect(recorded.contains("torGoDormantOnBackground"))
    }

    @Test("Cold background launch restores active foreground posture and Tor/Nostr on didBecomeActive without scenePhase change")
    func coldBackgroundLaunchRestoresForegroundOnDidBecomeActive() async throws {
        let suiteName = "runtime-cold-bg-open-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let isBackgrounded = Box(true)
        let torForeground = Box(true)
        let torReady = Box(false)
        let events = Box<[String]>([])
        let activationSubject = PassthroughSubject<Bool, Never>()
        let activationAllowed = Box(false)
        let torEntered = WakeAsyncGate()
        let releaseTor = WakeAsyncGate()

        var deps = makeDeps(locationManager: makeLocationManager(), torEnforced: true, userTorEnabled: true, torAutoStartAllowed: true)
        deps.prefetchGeoRelays = { events.withLock { $0.append("prefetchGeoRelays") } }
        deps.activationAllowedPublisher = { activationSubject.eraseToAnyPublisher() }
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torIsAutoStartAllowed = { true }
        deps.startNetworkActivation = {
            activationAllowed.withLock { $0 = true }
            activationSubject.send(true)
        }
        deps.rebuildTorURLSession = { events.withLock { $0.append("rebuildTorURLSession") } }
        deps.resetAllNostrConnections = { events.withLock { $0.append("resetAllNostrConnections") } }
        deps.torIsReady = { torReady.withLock { $0 } }
        deps.setTorAppForeground = { flag in
            torForeground.withLock { $0 = flag }
            events.withLock { $0.append("setTorAppForeground(\(flag))") }
        }
        deps.torEnsureRunningOnForeground = { events.withLock { $0.append("torEnsureRunningOnForeground") } }
        deps.torAwaitReady = { _ in
            await torEntered.open()
            await releaseTor.wait()
            torReady.withLock { $0 = true }
            return true
        }
        deps.isApplicationBackgrounded = { isBackgrounded.withLock { $0 } }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )
        #expect(runtime.didEnterBackground)
        #expect(!runtime.chatViewModel.isAppActive)
        #expect(!torForeground.withLock { $0 })

        // Simulate a background push activating network while cold (geo work stays deferred).
        activationAllowed.withLock { $0 = true }
        activationSubject.send(true)
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(!events.withLock { $0 }.contains("prefetchGeoRelays"))

        // User opens the app: UIApplication posts didBecomeActive without SwiftUI emitting a scenePhase change.
        isBackgrounded.withLock { $0 = false }
        runtime.handleDidBecomeActiveNotification()
        #expect(!runtime.didEnterBackground)
        #expect(runtime.chatViewModel.isAppActive)
        #expect(torForeground.withLock { $0 })
        await torEntered.wait()

        // A follow-up `start()` or active transition while `torAwaitReady` is still pending
        // must not cancel the in-flight `foregroundTorReconnectTask`.
        runtime.start()
        runtime.handleDidBecomeActiveNotification()
        await releaseTor.open()

        let reconnected = await TestHelpers.waitUntil(
            { events.withLock { $0 }.contains("resetAllNostrConnections") },
            timeout: TestConstants.settleTimeout
        )
        #expect(reconnected)
        let recorded = events.withLock { $0 }
        #expect(recorded.contains("prefetchGeoRelays"))
        #expect(recorded.filter { $0 == "rebuildTorURLSession" }.count == 1)
        #expect(recorded.filter { $0 == "resetAllNostrConnections" }.count == 1)
        #expect(recorded.contains("torEnsureRunningOnForeground"))
    }

    @Test("Notification responses bump landing tokens and snapshot unread anchors even when the conversation is already open")
    func notificationResponsesTriggerLandingAndUnreadAnchors() async {
        let locationManager = makeLocationManager()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(locationManager: locationManager)
        )
        let peerID = PeerID(str: "0102030405060708")
        let convID = ConversationID.directPeer(peerID)

        // Seed 2 read messages + 2 unread messages in the DM.
        for i in 0..<4 {
            runtime.conversations.append(
                BitchatMessage(
                    id: "dm-\(i)",
                    sender: "Alice",
                    content: "msg \(i)",
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peerID
                ),
                to: convID
            )
        }
        runtime.conversations.markUnread(convID, firstUnreadMessageID: "dm-2")

        let initialPrivateToken = runtime.privateInboxModel.landingRequestToken
        runtime.handleNotificationResponse(
            identifier: "private-test-1",
            userInfo: ["peerID": peerID.id]
        )

        #expect(runtime.privateInboxModel.selectedPeerID == peerID)
        #expect(runtime.privateInboxModel.unreadAnchorMessageID(for: peerID) == "dm-2")
        #expect(runtime.privateInboxModel.landingRequestToken == initialPrivateToken + 1)

        // Tapping a second notification while the SAME DM is already open still bumps
        // the landing token so an already-mounted sheet scrolls to the new message.
        runtime.conversations.append(
            BitchatMessage(
                id: "dm-4",
                sender: "Alice",
                content: "arrived while backgrounded",
                timestamp: Date(timeIntervalSince1970: 1_700_000_010),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: convID
        )
        runtime.conversations.clearSessionUnreadAnchor(for: convID)
        runtime.conversations.markUnread(convID, firstUnreadMessageID: "dm-4")

        runtime.handleNotificationResponse(
            identifier: "private-test-2",
            userInfo: ["peerID": peerID.id]
        )
        #expect(runtime.privateInboxModel.unreadAnchorMessageID(for: peerID) == "dm-4")
        #expect(runtime.privateInboxModel.landingRequestToken == initialPrivateToken + 2)

        // Nearby mesh notification bumps the public landing token.
        let initialPublicToken = runtime.publicChatModel.landingRequestToken
        runtime.handleNotificationResponse(
            identifier: "mention-mesh-1",
            userInfo: ["target": NotificationService.nearbyTargetValue]
        )
        #expect(runtime.publicChatModel.landingRequestToken == initialPublicToken + 1)

        // Geohash notification switches Place mode back to chat and bumps public landing.
        let initialPlaceModeToken = runtime.appChromeModel.requestPlaceChatModeToken
        runtime.handleNotificationResponse(
            identifier: "geo-activity-u4pru",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(runtime.appChromeModel.requestPlaceChatModeToken == initialPlaceModeToken + 1)
        #expect(runtime.publicChatModel.landingRequestToken == initialPublicToken + 2)
    }

    #if os(macOS)
    @Test("handleMacDidBecomeActiveNotification prunes expired private messages before marking visible messages as read and guards on networkActivationAllowed")
    func macActivationPrunesExpiredPrivateMessagesBeforeMarkingRead() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let locationManager = makeLocationManager()
            let suiteName = "runtime-mac-active-prune-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(locationManager: locationManager),
                transport: transport,
                userDefaults: defaults
            )

            let peer = PeerID(str: "0123456789abcdef")
            transport.connectedPeers.insert(peer)
            let convID = ConversationID.directPeer(peer)
            let now = Date()
            let expiredMsg = BitchatMessage(
                id: "mac-active-expired-1",
                sender: "Alice",
                content: "expired before focus",
                timestamp: now.addingTimeInterval(-(25 * 3_600)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            )
            let freshMsg = BitchatMessage(
                id: "mac-active-fresh-1",
                sender: "Alice",
                content: "still active",
                timestamp: now.addingTimeInterval(-30),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            )
            _ = runtime.conversations.append(expiredMsg, to: convID)
            _ = runtime.conversations.append(freshMsg, to: convID)
            runtime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)
            runtime.chatViewModel.selectedPrivateChatPeer = peer
            runtime.chatViewModel.setAppActive(false)

            // Blocked panic-recovery state still marks app active but must not prune or emit read receipts.
            runtime.chatViewModel.setPanicRecoveryBlocked(true)
            runtime.handleMacDidBecomeActiveNotification()
            #expect(runtime.chatViewModel.isAppActive)
            #expect(runtime.conversations.conversationsByID[convID]?.messages.map(\.id) == [
                "mac-active-expired-1",
                "mac-active-fresh-1"
            ])
            #expect(transport.sentReadReceipts.isEmpty)

            // Unblocked activation prunes expired messages before marking remaining visible messages read.
            runtime.chatViewModel.setPanicRecoveryBlocked(false)
            runtime.chatViewModel.setAppActive(false)
            runtime.handleMacDidBecomeActiveNotification()
            #expect(runtime.chatViewModel.isAppActive)
            #expect(runtime.conversations.conversationsByID[convID]?.messages.map(\.id) == ["mac-active-fresh-1"])
            let receiptedMessageIDs = transport.sentReadReceipts.map(\.receipt.originalMessageID)
            #expect(receiptedMessageIDs == ["mac-active-fresh-1"])
        }
    }

    @Test("handleMacSystemWake prunes expired private messages even when Nostr activation is disabled and guards on networkActivationAllowed")
    func macSystemWakePrunesExpiredPrivateMessagesOfflineAndOnline() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let offlineLoc = makeLocationManager()
            let offlineSuite = "runtime-mac-wake-offline-\(UUID().uuidString)"
            let offlineDefaults = UserDefaults(suiteName: offlineSuite)!
            defer { offlineDefaults.removePersistentDomain(forName: offlineSuite) }

            var offlineDeps = makeDeps(
                locationManager: offlineLoc,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
            offlineDeps.activationAllowed = { false }
            let offlineRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: offlineDeps,
                transport: MockTransport(),
                userDefaults: offlineDefaults
            )

            let peer = PeerID(str: "fedcba9876543210")
            let convID = ConversationID.directPeer(peer)
            let now = Date()
            _ = offlineRuntime.conversations.append(
                BitchatMessage(
                    id: "wake-expired-offline",
                    sender: "Bob",
                    content: "old mesh secret",
                    timestamp: now.addingTimeInterval(-(25 * 3_600)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: convID
            )
            _ = offlineRuntime.conversations.append(
                BitchatMessage(
                    id: "wake-fresh-offline",
                    sender: "Bob",
                    content: "recent mesh message",
                    timestamp: now.addingTimeInterval(-30),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: convID
            )
            offlineRuntime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)

            offlineRuntime.chatViewModel.setPanicRecoveryBlocked(true)
            offlineRuntime.handleMacSystemWake()
            #expect(offlineRuntime.conversations.conversationsByID[convID]?.messages.map(\.id) == [
                "wake-expired-offline",
                "wake-fresh-offline"
            ])

            offlineRuntime.chatViewModel.setPanicRecoveryBlocked(false)
            offlineRuntime.handleMacSystemWake()
            #expect(offlineRuntime.conversations.conversationsByID[convID]?.messages.map(\.id) == [
                "wake-fresh-offline"
            ])

            // Online wake also prunes expired private messages alongside Nostr reconnect.
            let onlineLoc = makeLocationManager()
            let onlineSuite = "runtime-mac-wake-online-\(UUID().uuidString)"
            let onlineDefaults = UserDefaults(suiteName: onlineSuite)!
            defer { onlineDefaults.removePersistentDomain(forName: onlineSuite) }

            var resetCount = 0
            var onlineDeps = makeDeps(
                locationManager: onlineLoc,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
            onlineDeps.activationAllowed = { true }
            onlineDeps.resetAllNostrConnections = { resetCount += 1 }
            let onlineRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: onlineDeps,
                transport: MockTransport(),
                userDefaults: onlineDefaults
            )

            _ = onlineRuntime.conversations.append(
                BitchatMessage(
                    id: "wake-expired-online",
                    sender: "Carol",
                    content: "old online secret",
                    timestamp: now.addingTimeInterval(-(25 * 3_600)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: convID
            )
            onlineRuntime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)
            onlineRuntime.handleMacSystemWake()
            #expect(onlineRuntime.conversations.conversationsByID[convID]?.messages.isEmpty == true)
            #expect(resetCount == 1)
        }
    }

    @Test("macOS willSleep clears active state, panic lock blocks BLE read receipts, and relay reconnect prunes expired DMs before receipting")
    func macSleepPanicAndRelayReconnectGuardReadReceipts() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-mac-sleep-receipts-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let relaySubject = CurrentValueSubject<Bool, Never>(false)
            let dmNostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { nil },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in completion(true) },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { relaySubject.eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )

            let transport = MockTransport()
            let isMacAppActive = Box<Bool>(true)
            var wakeDeps = makeDeps(locationManager: LocationChannelManager(storage: defaults))
            wakeDeps.isMacApplicationActive = { isMacAppActive.withLock { $0 } }
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: wakeDeps,
                transport: transport,
                nostrTransport: dmNostrTransport,
                userDefaults: defaults
            )

            let peer = PeerID(str: "1234567890abcdef")
            transport.connectedPeers.insert(peer)
            runtime.chatViewModel.selectedPrivateChatPeer = peer
            runtime.chatViewModel.setAppActive(true)

            // 1. NSWorkspace.willSleepNotification clears isAppActive so wake-race BLE arrivals before didWake do not send READ receipts.
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
            let clearedOnSleep = await TestHelpers.waitUntil(
                { !runtime.chatViewModel.isAppActive },
                timeout: TestConstants.settleTimeout
            )
            #expect(clearedOnSleep)

            runtime.chatViewModel.privateConversationCoordinator.handlePrivateMessage(
                BitchatMessage(
                    id: "while-asleep-ble-1",
                    sender: "Alice",
                    content: "arrived during wake race",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                )
            )
            #expect(transport.sentReadReceipts.isEmpty)

            // 1b. Focus-preserving macOS wake (NSApp.isActive == true, without NSApplication.didBecomeActiveNotification)
            // prunes expired disappearing DMs first, then restores isAppActive and receipts unexpired unread rows;
            // unfocused wakes (NSApp.isActive == false) keep isAppActive false.
            let wakeNow = Date()
            _ = runtime.conversations.append(
                BitchatMessage(
                    id: "wake-focus-expired-1",
                    sender: "Alice",
                    content: "expired during sleep",
                    timestamp: wakeNow.addingTimeInterval(-(25 * 3_600)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: .directPeer(peer)
            )
            runtime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)

            isMacAppActive.withLock { $0 = false }
            runtime.handleMacSystemWake()
            #expect(!runtime.chatViewModel.isAppActive)
            #expect(runtime.conversations.conversationsByID[.directPeer(peer)]?.messages.map(\.id) == ["while-asleep-ble-1"])
            #expect(transport.sentReadReceipts.isEmpty)

            isMacAppActive.withLock { $0 = true }
            runtime.handleMacSystemWake()
            #expect(runtime.chatViewModel.isAppActive)
            #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["while-asleep-ble-1"])
            runtime.chatViewModel.encryptedHistoryStore.setTimer(.off, for: peer)

            // 2. While panicRecoveryBlocked == true, BLE read receipts must also stay blocked even after macOS focus sets isAppActive == true.
            runtime.chatViewModel.setPanicRecoveryBlocked(true)
            runtime.handleMacDidBecomeActiveNotification()
            #expect(runtime.chatViewModel.isAppActive)
            runtime.chatViewModel.privateConversationCoordinator.handlePrivateMessage(
                BitchatMessage(
                    id: "panic-locked-ble-1",
                    sender: "Alice",
                    content: "arrived while panic locked",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                )
            )
            runtime.chatViewModel.retryPendingReadReceiptsIfViewing(peerIDAliases: [peer])
            #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["while-asleep-ble-1"])

            // 3. Relay connectivity recovery (`flushNostrConnectivityRecovery`) prunes expired disappearing DMs before scanning for read receipts.
            runtime.chatViewModel.setPanicRecoveryBlocked(false)
            runtime.conversations.clear(.directPeer(peer))
            let now = Date()
            _ = runtime.conversations.append(
                BitchatMessage(
                    id: "reconnect-expired-1",
                    sender: "Alice",
                    content: "expired before relay reconnect",
                    timestamp: now.addingTimeInterval(-(25 * 3_600)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: .directPeer(peer)
            )
            _ = runtime.conversations.append(
                BitchatMessage(
                    id: "reconnect-fresh-1",
                    sender: "Alice",
                    content: "still valid on reconnect",
                    timestamp: now.addingTimeInterval(-20),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: .directPeer(peer)
            )
            runtime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)

            relaySubject.send(true)
            let receiptedFreshOnly = await TestHelpers.waitUntil(
                { transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["while-asleep-ble-1", "reconnect-fresh-1"] },
                timeout: TestConstants.settleTimeout
            )
            #expect(receiptedFreshOnly)
            #expect(runtime.conversations.conversationsByID[.directPeer(peer)]?.messages.map(\.id) == ["reconnect-fresh-1"])
            #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["while-asleep-ble-1", "reconnect-fresh-1"])
        }
    }

    @Test("handleMacDidBecomeActiveNotification flushes unconfirmed Nostr PMs, pending group Nostr deliveries, and pending GeoDMs")
    func macActivationFlushesPendingNostrDeliveries() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let locationManager = makeLocationManager()
            let suiteName = "runtime-mac-active-flush-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let senderIdentity = try NostrIdentity.generate()
            let remotePMIdentity = try NostrIdentity.generate()
            let remoteGroupIdentity = try NostrIdentity.generate()
            let remoteGeoIdentity = try NostrIdentity.generate()

            let relayAccepts = Box<Bool>(false)
            let expectingSends = Box<Bool>(true)
            let blockedSendViolations = Box<Int>(0)
            let dmSends = Box<Int>(0)
            let geoSends = Box<Int>(0)

            let dmNostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { senderIdentity },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in
                        if !expectingSends.withLock({ $0 }) {
                            blockedSendViolations.withLock { $0 += 1 }
                        }
                        dmSends.withLock { $0 += 1 }
                        completion(relayAccepts.withLock { $0 })
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )
            let geoNostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { senderIdentity },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in
                        if !expectingSends.withLock({ $0 }) {
                            blockedSendViolations.withLock { $0 += 1 }
                        }
                        geoSends.withLock { $0 += 1 }
                        completion(relayAccepts.withLock { $0 })
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore(),
                    geohashForIdentity: { _ in "u4pru" }
                )
            )

            let allowNostr = Box<Bool>(true)
            var deps = makeDeps(locationManager: locationManager)
            deps.activationAllowed = { allowNostr.withLock { $0 } }

            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: deps,
                transport: transport,
                nostrTransport: dmNostrTransport,
                userDefaults: defaults
            )
            defer { runtime.chatViewModel.groupStore.wipe() }
            runtime.chatViewModel.geohashNostrTransportStorage = geoNostrTransport

            // Drain the initial NostrTransport relayConnectivity startup hop before seeding pending work.
            await Task.yield()

            // Seed peer route & group membership before queuing deliveries so Combine
            // route sync runs before the unconfirmed messages are sent.
            let dmNoiseKey = Data(repeating: 0x31, count: 32)
            let dmPeerID = PeerID(hexData: dmNoiseKey)
            let dmMessageID = "mac-flush-dm-1"
            _ = runtime.chatViewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: dmNoiseKey,
                nostrPubkey: remotePMIdentity.publicKeyHex,
                nickname: "Alice"
            )

            let myFingerprint = transport.noiseIdentityFingerprint()
            let myMember = GroupMember(
                fingerprint: myFingerprint,
                signingKey: transport.noiseSigningPublicKeyData(),
                nickname: "Me",
                nostrPubkeyHex: senderIdentity.publicKeyHex
            )
            let remoteFingerprint = Data(repeating: 0x42, count: 32).sha256Fingerprint()
            let remoteMember = GroupMember(
                fingerprint: remoteFingerprint,
                signingKey: Data(repeating: 0x43, count: 32),
                nickname: "Bob",
                nostrPubkeyHex: remoteGroupIdentity.publicKeyHex
            )
            let groupID = Data(repeating: 0x55, count: 16)
            let group = BitchatGroup(
                groupID: groupID,
                name: "Crew",
                epoch: 1,
                members: [myMember, remoteMember],
                creatorFingerprint: myFingerprint
            )
            let groupKey = Data(repeating: 0x66, count: 32)
            #expect(runtime.chatViewModel.groupStore.upsert(group, key: groupKey))
            let groupPeerID = group.peerID

            let routeReady = await TestHelpers.waitUntil(
                { dmNostrTransport.isPeerReachable(dmPeerID) },
                timeout: TestConstants.settleTimeout
            )
            #expect(routeReady)

            // 1. Seed an unconfirmed 1:1 Nostr PM in MessageRouter.
            _ = runtime.conversations.append(
                BitchatMessage(
                    id: dmMessageID,
                    sender: "Me",
                    content: "pending dm",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "Alice",
                    senderPeerID: transport.myPeerID,
                    deliveryStatus: .sending
                ),
                to: .directPeer(dmPeerID)
            )
            runtime.chatViewModel.messageRouter.sendPrivate(
                "pending dm",
                to: dmPeerID,
                recipientNickname: "Alice",
                messageID: dmMessageID
            )

            // 2. Seed a pending hybrid group Nostr delivery in GroupOutboxStore.
            runtime.chatViewModel.groupCoordinator.sendGroupMessage("pending group", to: groupPeerID)

            // 3. Seed a pending GeoDM in ChatPrivateConversationCoordinator.
            let geoPeerID = PeerID(nostr_: remoteGeoIdentity.publicKeyHex)
            runtime.chatViewModel.registerGeoDMGeohash("u4pru", for: geoPeerID)
            runtime.chatViewModel.registerNostrKeyMapping(remoteGeoIdentity.publicKeyHex, for: geoPeerID)
            runtime.chatViewModel.privateConversationCoordinator.sendGeohashDM("pending geo", to: geoPeerID)

            let initialAttemptsDone = await TestHelpers.waitUntil(
                { dmSends.withLock { $0 } == 2 && geoSends.withLock { $0 } == 1 },
                timeout: TestConstants.settleTimeout
            )
            #expect(initialAttemptsDone)

            let groupMessage = try #require(
                runtime.conversations.conversationsByID[.directPeer(groupPeerID)]?.messages.first
            )
            let geoMessage = try #require(
                runtime.conversations.conversationsByID[.directPeer(geoPeerID)]?.messages.first
            )
            #expect(runtime.conversations.deliveryStatus(forMessageID: dmMessageID) == .sending)
            #expect(groupMessage.deliveryStatus == .sending)
            #expect(geoMessage.deliveryStatus == .sending)

            // Activation while panic-recovery blocked must NOT flush or send Nostr receipts.
            expectingSends.withLock { $0 = false }
            runtime.chatViewModel.setPanicRecoveryBlocked(true)
            #expect(!runtime.chatViewModel.messageRouter.sendReadReceipt(
                ReadReceipt(originalMessageID: "rr-panic-blocked", readerID: transport.myPeerID, readerNickname: "Me"),
                to: dmPeerID
            ))
            runtime.handleMacDidBecomeActiveNotification()
            await Task.yield()
            await Task.yield()
            #expect(blockedSendViolations.withLock { $0 } == 0)
            #expect(dmSends.withLock { $0 } == 2)
            #expect(geoSends.withLock { $0 } == 1)

            // Disabling Nostr activation while `networkActivationAllowed` is true also blocks all three queues and 1:1 Nostr READ receipts.
            runtime.chatViewModel.setPanicRecoveryBlocked(false)
            allowNostr.withLock { $0 = false }
            #expect(!runtime.chatViewModel.canSendGeohashReadReceipt)
            #expect(!runtime.chatViewModel.messageRouter.sendReadReceipt(
                ReadReceipt(originalMessageID: "rr-nostr-disabled", readerID: transport.myPeerID, readerNickname: "Me"),
                to: dmPeerID
            ))
            runtime.handleMacDidBecomeActiveNotification()
            await Task.yield()
            await Task.yield()
            #expect(blockedSendViolations.withLock { $0 } == 0)
            #expect(dmSends.withLock { $0 } == 2)
            #expect(geoSends.withLock { $0 } == 1)
            #expect(runtime.conversations.deliveryStatus(forMessageID: dmMessageID) == .sending)
            #expect(runtime.conversations.deliveryStatus(forMessageID: groupMessage.id) == .sending)
            #expect(runtime.conversations.deliveryStatus(forMessageID: geoMessage.id) == .sending)

            // Relays recover and Nostr activation reopens; macOS activation flushes all three queues cleanly.
            relayAccepts.withLock { $0 = true }
            expectingSends.withLock { $0 = true }
            allowNostr.withLock { $0 = true }
            #expect(runtime.chatViewModel.canSendGeohashReadReceipt)
            runtime.handleMacDidBecomeActiveNotification()

            let flushed = await TestHelpers.waitUntil(
                {
                    dmSends.withLock { $0 } == 4
                        && geoSends.withLock { $0 } == 2
                        && runtime.conversations.deliveryStatus(forMessageID: dmMessageID) == .sent
                        && runtime.conversations.deliveryStatus(forMessageID: groupMessage.id) == .sent
                        && runtime.conversations.deliveryStatus(forMessageID: geoMessage.id) == .sent
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(flushed)
            #expect(blockedSendViolations.withLock { $0 } == 0)
            #expect(dmSends.withLock { $0 } == 4)
            #expect(geoSends.withLock { $0 } == 2)
        }
    }

    @Test("AppRuntime preserves injected nostrTransport and activationAllowed when transport is omitted")
    func macAppRuntimeDefaultTransportForwardsNostrDependencies() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let locationManager = makeLocationManager()
            let allowNostr = Box<Bool>(false)
            var deps = makeDeps(locationManager: locationManager)
            deps.activationAllowed = { allowNostr.withLock { $0 } }

            let injectedNostr = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { nil },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in completion(false) },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(false).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: deps,
                nostrTransport: injectedNostr
            )
            #expect(runtime.chatViewModel.messageRouter.nostrTransport === injectedNostr)
            #expect(!runtime.chatViewModel.isNostrActivationAllowed())
            allowNostr.withLock { $0 = true }
            #expect(runtime.chatViewModel.isNostrActivationAllowed())
        }
    }

    @Test("handleMacDidBecomeActiveNotification recovers disconnected DM relays and wakes dormant Tor before flushing")
    func macActivationRecoversDisconnectedRelaysAndDormantTor() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            // 1. Direct Nostr mode (Tor disabled): refocusing after resignActive recovers and connects DM relays.
            let directSuite = "runtime-mac-direct-recover-\(UUID().uuidString)"
            let directDefaults = UserDefaults(suiteName: directSuite)!
            defer { directDefaults.removePersistentDomain(forName: directSuite) }

            let recoverCalls = Box<Int>(0)
            let connectCalls = Box<Int>(0)
            var directDeps = makeDeps(
                locationManager: LocationChannelManager(storage: directDefaults),
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
            directDeps.isNostrDMRelayConnected = { false }
            directDeps.recoverFailedNostrRelays = { recoverCalls.withLock { $0 += 1 } }
            directDeps.connectNostrRelays = { connectCalls.withLock { $0 += 1 } }

            let directRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: directDeps,
                transport: MockTransport(),
                userDefaults: directDefaults
            )
            directRuntime.chatViewModel.setAppActive(false)
            directRuntime.handleMacDidBecomeActiveNotification()

            #expect(directRuntime.chatViewModel.isAppActive)
            #expect(recoverCalls.withLock { $0 } == 1)
            #expect(connectCalls.withLock { $0 } == 1)

            // 2. Tor mode with dormant Tor (!torIsReadyOrStarting): refocusing wakes Tor, rebuilds session, and resets Nostr connections.
            let torSuite = "runtime-mac-tor-recover-\(UUID().uuidString)"
            let torDefaults = UserDefaults(suiteName: torSuite)!
            defer { torDefaults.removePersistentDomain(forName: torSuite) }

            let torEvents = Box<[String]>([])
            var torDeps = makeDeps(
                locationManager: LocationChannelManager(storage: torDefaults),
                torEnforced: true,
                userTorEnabled: true,
                torAutoStartAllowed: true,
                torIsReady: false
            )
            torDeps.torIsReadyOrStarting = { false }
            torDeps.torEnsureRunningOnForeground = { torEvents.withLock { $0.append("torEnsureRunning") } }
            torDeps.rebuildTorURLSession = { torEvents.withLock { $0.append("rebuildSession") } }
            torDeps.torAwaitReady = { _ in
                torEvents.withLock { $0.append("torAwaitReady") }
                return true
            }
            torDeps.resetAllNostrConnections = { torEvents.withLock { $0.append("resetConnections") } }

            let torRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: torDeps,
                transport: MockTransport(),
                userDefaults: torDefaults
            )
            torRuntime.chatViewModel.setAppActive(false)
            torRuntime.handleMacDidBecomeActiveNotification()

            let reconnected = await TestHelpers.waitUntil(
                { torEvents.withLock { $0 }.contains("resetConnections") },
                timeout: TestConstants.settleTimeout
            )
            #expect(reconnected)
            #expect(torEvents.withLock { $0 } == [
                "rebuildSession",
                "torEnsureRunning",
                "torAwaitReady",
                "resetConnections"
            ])
        }
    }

    @Test("macOS focus and activation reopen flush queued favorite signals, BLE-failover DMs, and bridge courier deposits")
    func macActivationAndReopenFlushFavoritesFailoverDMsAndBridgeDeposits() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-mac-full-flush-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let senderIdentity = try NostrIdentity.generate()
            let favPeerIdentity = try NostrIdentity.generate()
            let favNoiseKey = Data(repeating: 0x71, count: 32)
            let favPeerID = PeerID(hexData: favNoiseKey)
            let favRelationship = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: favNoiseKey,
                peerNostrPublicKey: favPeerIdentity.npub,
                peerNickname: "FavAlice",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(),
                lastUpdated: Date()
            )

            let favoriteEvents = Box<Int>(0)
            let confirmedDMSends = Box<Int>(0)
            let dmNostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [favNoiseKey: favRelationship] },
                    favoriteStatusForNoiseKey: { key in key == favNoiseKey ? favRelationship : nil },
                    favoriteStatusForPeerID: { id in
                        (id == favPeerID || id == favPeerID.toShort()) ? favRelationship : nil
                    },
                    currentIdentity: { senderIdentity },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in
                        favoriteEvents.withLock { $0 += 1 }
                    },
                    sendEventImmediately: { _, completion in
                        confirmedDMSends.withLock { $0 += 1 }
                        completion(true)
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )

            let allowFlag = Box<Bool>(false)
            let activationSubject = CurrentValueSubject<Bool, Never>(false)
            var deps = makeDeps(
                locationManager: LocationChannelManager(storage: defaults),
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
            deps.activationAllowed = { allowFlag.withLock { $0 } }
            deps.activationAllowedPublisher = { activationSubject.eraseToAnyPublisher() }
            deps.isNostrDMRelayConnected = { true }

            let ble = MockTransport()
            let offlineBridgeKey = Data(repeating: 0x82, count: 32)
            let offlineBridgePeer = PeerID(hexData: offlineBridgeKey)
            ble.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: offlineBridgePeer,
                    nickname: "OfflineBob",
                    isConnected: false,
                    noisePublicKey: offlineBridgeKey,
                    lastSeen: Date(),
                    isVerified: true
                )
            ])

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: deps,
                transport: ble,
                nostrTransport: dmNostrTransport,
                userDefaults: defaults
            )
            await Task.yield()

            let bridgeDeposits = Box<Int>(0)
            runtime.chatViewModel.messageRouter.bridgeCourierDeposit = { _, _, _, completion in
                guard allowFlag.withLock({ $0 }) else {
                    completion(false)
                    return
                }
                bridgeDeposits.withLock { $0 += 1 }
                completion(true)
            }

            // 1. Queue a favorite notification and a bridge-eligible offline DM while Nostr activation is off.
            runtime.chatViewModel.messageRouter.sendFavoriteNotification(to: favPeerID, isFavorite: true)
            runtime.chatViewModel.messageRouter.sendPrivate(
                "for focus bridge drop",
                to: offlineBridgePeer,
                recipientNickname: "OfflineBob",
                messageID: "focus-bridge-dm-1"
            )
            #expect(favoriteEvents.withLock { $0 } == 0)
            #expect(bridgeDeposits.withLock { $0 } == 0)
            #expect(confirmedDMSends.withLock { $0 } == 0)

            // 2. Reopen activation without firing publisher yet, then focus on macOS: favorite toggle & bridge deposit flush.
            allowFlag.withLock { $0 = true }
            runtime.handleMacDidBecomeActiveNotification()
            let focusFlushed = await TestHelpers.waitUntil(
                { favoriteEvents.withLock { $0 } == 1 && bridgeDeposits.withLock { $0 } == 1 },
                timeout: TestConstants.settleTimeout
            )
            #expect(focusFlushed)

            // 3. Reopening activation via `activationAllowedPublisher` while DM relays are already connected also flushes router queues without needing window refocus.
            allowFlag.withLock { $0 = false }
            activationSubject.send(false)
            await Task.yield()
            runtime.chatViewModel.messageRouter.sendFavoriteNotification(to: favPeerID, isFavorite: false)
            #expect(favoriteEvents.withLock { $0 } == 1)

            allowFlag.withLock { $0 = true }
            activationSubject.send(true)
            let publisherFlushed = await TestHelpers.waitUntil(
                { favoriteEvents.withLock { $0 } == 2 },
                timeout: TestConstants.settleTimeout
            )
            #expect(publisherFlushed)
        }
    }
    #endif

    @Test("Nostr relay connect transition retries push registration")
    func nostrRelayConnectRetriesPushRegistration() async {
        let locationManager = makeLocationManager()
        let refreshPushCalls = Box<Int>(0)
        let nostrConnected = CurrentValueSubject<Bool, Never>(false)
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: locationManager,
                nostrConnected: nostrConnected.eraseToAnyPublisher(),
                refreshPushCalls: refreshPushCalls
            )
        )
        runtime.start()
        let initialSettled = await TestHelpers.waitUntil(
            { refreshPushCalls.withLock { $0 >= 1 } },
            timeout: TestConstants.settleTimeout
        )
        #expect(initialSettled)
        let baseline = refreshPushCalls.withLock { $0 }

        nostrConnected.send(true)
        let retriedOnConnect = await TestHelpers.waitUntil(
            { refreshPushCalls.withLock { $0 >= baseline + 1 } },
            timeout: TestConstants.settleTimeout
        )
        #expect(retriedOnConnect)
    }

    @Test("AppRuntime.applicationWillTerminate cleans ephemeral Blossom media in Everyday mode and wipes cache in Stealth mode")
    func applicationWillTerminateCleansEncryptedMediaCache() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-term-blossom-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-blossom-cache-\(UUID().uuidString)", isDirectory: true)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: isolatedCache)
            }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                try MainActor.assumeIsolated {
                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)

                    let runtime = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )

                    let ephPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                    let ephSealed = try EncryptedRemoteMedia.seal(plaintext: ephPlain)
                    let ephDesc = EncryptedRemoteMediaDescriptor(
                        v: EncryptedRemoteMediaDescriptor.currentVersion,
                        u: "https://blossom.example.com/\(ephSealed.cipherSha256Hex)",
                        k: Base64URLCoding.encode(ephSealed.keyData),
                        h: ephSealed.cipherSha256Hex,
                        p: ephSealed.plainSha256Hex,
                        m: "image/jpeg",
                        n: "runtime-eph.jpg",
                        s: ephPlain.count
                    )
                    let keepPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                    let keepSealed = try EncryptedRemoteMedia.seal(plaintext: keepPlain)
                    let keepDesc = EncryptedRemoteMediaDescriptor(
                        v: EncryptedRemoteMediaDescriptor.currentVersion,
                        u: "https://blossom.example.com/\(keepSealed.cipherSha256Hex)",
                        k: Base64URLCoding.encode(keepSealed.keyData),
                        h: keepSealed.cipherSha256Hex,
                        p: keepSealed.plainSha256Hex,
                        m: "image/jpeg",
                        n: "runtime-keep.jpg",
                        s: keepPlain.count
                    )

                    _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: ephPlain, descriptor: ephDesc, defaults: defaults))
                    _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: keepPlain, descriptor: keepDesc, defaults: defaults))

                    let ephPeer = PeerID(str: "3344556677889901")
                    let keepPeer = PeerID(str: "3344556677889902")
                    runtime.chatViewModel.encryptedHistoryStore.setTimer(.ephemeral, for: ephPeer)
                    runtime.chatViewModel.seedPrivateChat([
                        BitchatMessage(
                            id: "runtime-eph-msg",
                            sender: "Alice",
                            content: try EncryptedRemoteMedia.encodeMarker(ephDesc),
                            timestamp: Date(),
                            isRelay: false,
                            isPrivate: true,
                            senderPeerID: ephPeer
                        )
                    ], for: ephPeer)
                    runtime.chatViewModel.seedPrivateChat([
                        BitchatMessage(
                            id: "runtime-keep-msg",
                            sender: "Bob",
                            content: try EncryptedRemoteMedia.encodeMarker(keepDesc),
                            timestamp: Date(),
                            isRelay: false,
                            isPrivate: true,
                            senderPeerID: keepPeer
                        )
                    ], for: keepPeer)

                    runtime.applicationWillTerminate()
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: ephDesc) == nil)
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) != nil)

                    // Switching to Stealth wipes all remaining encrypted media cache on terminate.
                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    runtime.applicationWillTerminate()
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) == nil)

                    // Cold launch in Stealth or RAM-only mode sweeps leftover Blossom cache files immediately.
                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                    _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: keepPlain, descriptor: keepDesc, defaults: defaults))
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) != nil)

                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    _ = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) == nil)
                }
            }
        }
    }

    @Test("Background refresh heals local BLE mesh without activating Nostr or Tor when Push Wakeup is off")
    func backgroundRefreshPerformsLocalBLEHealthRefreshWithoutNostrOrTorWhenPushDisabled() async throws {
        let suiteName = "runtime-bg-ble-refresh-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let events = Box<[String]>([])
        let settledDuration = Box<TimeInterval?>(nil)
        var deps = makeDeps(locationManager: makeLocationManager())
        deps.activationAllowed = { false }
        deps.startNetworkActivation = { events.withLock { $0.append("startNetworkActivation") } }
        deps.connectNostrRelays = { events.withLock { $0.append("connectNostrRelays") } }
        deps.torEnsureRunningOnForeground = { events.withLock { $0.append("torEnsureRunningOnForeground") } }
        deps.isApplicationBackgrounded = { true }
        deps.isPushWakeupEnabled = { false }
        deps.backgroundMeshRefreshSettleSeconds = 0.01
        deps.sleepForBackgroundMeshRefresh = { duration in
            settledDuration.withLock { $0 = duration }
        }

        let transport = MockTransport()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: transport,
            userDefaults: defaults
        )

        let outcome = await runtime.performBackgroundRefreshWork()
        #expect(outcome == .noData)
        #expect(transport.backgroundMeshHealthRefreshCallCount == 1)
        #expect(settledDuration.withLock { $0 } == 0.01)
        #expect(events.withLock { $0 }.isEmpty)
    }

    #if os(iOS)
    @Test("iOS applicationWillTerminate preserves CoreBluetooth state restoration instead of calling stopServices")
    func iOSTerminationPreservesCoreBluetoothRestoration() throws {
        let suiteName = "runtime-ios-terminate-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockTransport()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(locationManager: makeLocationManager()),
            transport: transport,
            userDefaults: defaults
        )

        runtime.applicationWillTerminate()
        #expect(transport.prepareForSystemTerminationCallCount == 1)
        #expect(transport.stopServicesCallCount == 0)
    }

    @Test("iOS Bluetooth background restoration launch notifies transport")
    func iOSBluetoothRestorationLaunchNotifiesTransport() throws {
        let suiteName = "runtime-ios-bt-restore-launch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockTransport()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(locationManager: makeLocationManager()),
            transport: transport,
            userDefaults: defaults
        )

        runtime.handleBluetoothBackgroundRestorationLaunch(
            centralIdentifiers: [BLEService.centralRestorationID],
            peripheralIdentifiers: [BLEService.peripheralRestorationID]
        )
        #expect(transport.backgroundRestorationLaunches.count == 1)
        #expect(transport.backgroundRestorationLaunches.first?.centrals == [BLEService.centralRestorationID])
        #expect(transport.backgroundRestorationLaunches.first?.peripherals == [BLEService.peripheralRestorationID])
    }
    #endif

    @Test("AppRuntime preserves Stealth, global RAM-only, and per-chat timer suppression of self-copies across handleDidBecomeActiveNotification")
    func appRuntimePreservesSelfCopyPrivacyAcrossDidBecomeActive() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-selfcopy-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }

            var deps = makeDeps(locationManager: makeLocationManager())
            deps.hasLinkedDevices = { true }
            deps.isApplicationBackgrounded = { false }

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: deps,
                transport: MockTransport(),
                userDefaults: defaults
            )
            let nostrTransport = try #require(runtime.chatViewModel.messageRouter.nostrTransport)
            let peerA = PeerID(hexData: TestHelpers.generateRandomData(length: 32))
            let peerB = PeerID(hexData: TestHelpers.generateRandomData(length: 32))

            // Wait for initial async encrypted-history store load (if any) to settle.
            let settled = await TestHelpers.waitUntil(
                { !runtime.chatViewModel.encryptedHistoryStore.isLoadInFlight },
                timeout: TestConstants.settleTimeout
            )
            try #require(settled)

            // Everyday + .off permits self-copies at init and after foreground activation.
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerA) == true)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == true)

            // Per-chat ephemeral / disappearing timers block peerA while keeping peerB enabled across foregrounding.
            for timer in [DisappearingTimer.ephemeral, .hours24, .days7] {
                runtime.chatViewModel.setDisappearingTimer(timer, for: peerA)
                #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerA) == false)
                #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == true)
            }
            runtime.handleDidBecomeActiveNotification()
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerA) == false)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == true)

            let isolatedNotificationCenter = NotificationCenter()

            // Stealth Mode blocks both peers across foreground activation.
            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: isolatedNotificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == false)
            runtime.handleDidBecomeActiveNotification()
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerA) == false)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == false)

            // Global RAM-only in Everyday Mode blocks both peers across foreground activation.
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: isolatedNotificationCenter)
            PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: isolatedNotificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == false)
            runtime.handleDidBecomeActiveNotification()
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == false)

            // Re-enabling persistence restores peerB while peerA (.days7) stays suppressed.
            PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: isolatedNotificationCenter)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerA) == false)
            #expect(nostrTransport.shouldPublishMultiDeviceSelfCopies?(peerB) == true)
        }
    }

    @Test("AppRuntime preserves BLE media across restarts in Everyday mode and wipes it on Stealth transition, terminate, and cold launch")
    func localBLEMediaPersistenceFollowsPrivacyModeAcrossLifecycle() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-ble-media-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            nonisolated(unsafe) let isolatedDefaults = defaults
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-ble-media-\(UUID().uuidString)", isDirectory: true)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: mediaRoot)
            }

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: {
                    PrivacyModeSettings.shouldPersistPrivateHistory(in: isolatedDefaults)
                }
            )
            let ledgerURL = mediaRoot
                .appendingPathComponent("files", isDirectory: true)
                .appendingPathComponent(BLEPrivateMediaReceiptStore.ledgerFileName)
            let messageID = "media-00112233445566778899aabbccddeeff"

            try await MainActor.run {
                try LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                    // 1. Everyday Mode preserves saved BLE media and receipt ledger across terminate & cold launch.
                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)

                    let everydayImage = try #require(fileStore.save(
                        data: TestImageFixtures.makeJPEG(width: 4, height: 4),
                        preferredName: "everyday.jpg",
                        subdirectory: "images/incoming",
                        fallbackExtension: "jpg",
                        defaultPrefix: "img"
                    ))
                    let everydayVoice = try #require(fileStore.save(
                        data: Data([0x01, 0x02, 0x03]),
                        preferredName: "everyday.m4a",
                        subdirectory: "voicenotes/incoming",
                        fallbackExtension: "m4a",
                        defaultPrefix: "voice"
                    ))
                    #expect(fileStore.commitPrivateMediaFile(messageID: messageID, storedURL: everydayImage))
                    #expect(FileManager.default.fileExists(atPath: ledgerURL.path))

                    let everydayRuntime = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )
                    #expect(FileManager.default.fileExists(atPath: everydayImage.path))
                    #expect(FileManager.default.fileExists(atPath: everydayVoice.path))

                    everydayRuntime.applicationWillTerminate()
                    #expect(FileManager.default.fileExists(atPath: everydayImage.path))
                    #expect(FileManager.default.fileExists(atPath: everydayVoice.path))
                    let relaunchedEverydayStore = BLEIncomingFileStore(
                        baseDirectory: mediaRoot,
                        persistenceEnabledProvider: {
                            PrivacyModeSettings.shouldPersistPrivateHistory(in: isolatedDefaults)
                        }
                    )
                    #expect(relaunchedEverydayStore.privateMediaReceiptState(messageID: messageID) == .accepted(everydayImage))

                    // 2. Switching Everyday -> Stealth clears existing BLE media and receipts immediately.
                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    everydayRuntime.chatViewModel.clearPersistedPrivateHistory()
                    #expect(!FileManager.default.fileExists(atPath: everydayImage.path))
                    #expect(!FileManager.default.fileExists(atPath: everydayVoice.path))
                    #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
                    #expect(fileStore.privateMediaReceiptState(messageID: messageID) == .absent)

                    // 3. New Stealth BLE media works in RAM for the session without writing a ledger, then wipes on terminate.
                    let stealthImage = try #require(fileStore.save(
                        data: TestImageFixtures.makeJPEG(width: 4, height: 4),
                        preferredName: "stealth.jpg",
                        subdirectory: "images/incoming",
                        fallbackExtension: "jpg",
                        defaultPrefix: "img"
                    ))
                    #expect(fileStore.commitPrivateMediaFile(messageID: messageID, storedURL: stealthImage))
                    #expect(fileStore.privateMediaReceiptState(messageID: messageID) == .accepted(stealthImage))
                    #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))

                    everydayRuntime.applicationWillTerminate()
                    #expect(!FileManager.default.fileExists(atPath: stealthImage.path))
                    #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
                    #expect(fileStore.privateMediaReceiptState(messageID: messageID) == .absent)

                    // 3b. Switching Stealth -> Everyday and backgrounding/terminating flushes RAM receipts before restart.
                    let stealthToEverydayImage = try #require(fileStore.save(
                        data: TestImageFixtures.makeJPEG(width: 4, height: 4),
                        preferredName: "promoted.jpg",
                        subdirectory: "images/incoming",
                        fallbackExtension: "jpg",
                        defaultPrefix: "img"
                    ))
                    #expect(fileStore.commitPrivateMediaFile(messageID: messageID, storedURL: stealthToEverydayImage))
                    #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))

                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                    #if os(iOS)
                    everydayRuntime.handleScenePhaseChange(.background)
                    #else
                    everydayRuntime.applicationWillTerminate()
                    #endif
                    #expect(FileManager.default.fileExists(atPath: ledgerURL.path))
                    let flushedStore = BLEIncomingFileStore(
                        baseDirectory: mediaRoot,
                        persistenceEnabledProvider: {
                            PrivacyModeSettings.shouldPersistPrivateHistory(in: isolatedDefaults)
                        }
                    )
                    #expect(flushedStore.privateMediaReceiptState(messageID: messageID) == .accepted(stealthToEverydayImage))

                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    everydayRuntime.chatViewModel.clearPersistedPrivateHistory()

                    // 4. Cold launch after ungraceful kill in Stealth or RAM-only Everyday mode sweeps leftover BLE media.
                    let orphanStealthVoice = try #require(fileStore.save(
                        data: Data([0x04, 0x05]),
                        preferredName: "crash_orphan.m4a",
                        subdirectory: "voicenotes/incoming",
                        fallbackExtension: "m4a",
                        defaultPrefix: "voice"
                    ))
                    #expect(FileManager.default.fileExists(atPath: orphanStealthVoice.path))

                    _ = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )
                    #expect(!FileManager.default.fileExists(atPath: orphanStealthVoice.path))

                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults)
                    let ramOnlyRuntime = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )
                    let ramOnlyImage = try #require(fileStore.save(
                        data: TestImageFixtures.makeJPEG(width: 2, height: 2),
                        preferredName: "ram_only.jpg",
                        subdirectory: "images/incoming",
                        fallbackExtension: "jpg",
                        defaultPrefix: "img"
                    ))
                    #if os(iOS)
                    let everydayPTTChannel = SystemPTTChannelInfo(
                        channelKey: "mesh.public",
                        displayName: "Nearby (#mesh)",
                        target: .publicMesh
                    )
                    SystemPTTChannelManager.shared.joinChannel(everydayPTTChannel)
                    defer { SystemPTTChannelManager.shared.leaveCurrentChannel() }
                    #expect(SystemPTTChannelManager.shared.isActive)
                    #expect(SystemPTTChannelManager.shared.activeChannel == everydayPTTChannel)
                    #endif
                    ramOnlyRuntime.applicationWillTerminate()
                    #expect(!FileManager.default.fileExists(atPath: ramOnlyImage.path))
                    #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
                    #if os(iOS)
                    #expect(SystemPTTChannelManager.shared.isActive)
                    #expect(SystemPTTChannelManager.shared.activeChannel == everydayPTTChannel)
                    SystemPTTChannelManager.shared.leaveCurrentChannel()
                    #endif

                    // 5. Real BLEService transport suspends and drains its messageQueue before wipe on terminate.
                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    let bleKeychain = MockKeychain()
                    let bleBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
                    let bleService = BLEService(
                        keychain: bleKeychain,
                        idBridge: bleBridge,
                        identityManager: MockIdentityManager(bleKeychain),
                        initializeBluetoothManagers: false,
                        incomingFileStore: fileStore
                    )
                    let bleRuntime = AppRuntime(
                        keychain: bleKeychain,
                        idBridge: bleBridge,
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: bleService,
                        userDefaults: defaults
                    )
                    let bleStealthImage = try #require(fileStore.save(
                        data: TestImageFixtures.makeJPEG(width: 2, height: 2),
                        preferredName: "ble_stealth.jpg",
                        subdirectory: "images/incoming",
                        fallbackExtension: "jpg",
                        defaultPrefix: "img"
                    ))
                    #expect(!bleService.engine.isPanicSuspended)
                    bleRuntime.applicationWillTerminate()
                    #expect(bleService.engine.isPanicSuspended)
                    #expect(!FileManager.default.fileExists(atPath: bleStealthImage.path))
                    #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
                }
            }
        }
    }

    @MainActor
    @Test("AppRuntime stops active live-voice captures and joins off-main image writers before Stealth terminate wipe")
    func applicationWillTerminateJoinsImagePrepAndLiveVoiceBeforeWipe() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-ble-term-fence-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-ble-term-fence-\(UUID().uuidString)", isDirectory: true)
            let terminateSourceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-term-src-\(UUID().uuidString).jpg")
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: mediaRoot)
                try? FileManager.default.removeItem(at: terminateSourceURL)
            }
            try TestImageFixtures.makeJPEG(width: 2, height: 2).write(to: terminateSourceURL, options: .atomic)

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { false }
            )
            PrivacyModeSettings.setMode(.stealth, in: defaults)
            let voiceBurstID = Data(repeating: 0x5A, count: VoiceBurstPacket.burstIDSize)
            let outgoingDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                in: mediaRoot,
                subdirectory: "images/outgoing"
            )
            let delayedOutgoingURL = outgoingDir.appendingPathComponent("image_term_inflight.jpg")

            final class TerminatePrepGate: @unchecked Sendable {
                private let lock = NSLock()
                let started = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                private var finished = false
                let outputURL: URL
                init(outputURL: URL) { self.outputURL = outputURL }
                var hasFinished: Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return finished
                }
                func run() throws -> ChatPreparedImage {
                    started.signal()
                    release.wait()
                    let data = TestImageFixtures.makeJPEG(width: 2, height: 2)
                    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: outputURL, options: .atomic)
                    lock.lock()
                    finished = true
                    lock.unlock()
                    let packet = BitchatFilePacket(fileName: outputURL.lastPathComponent, fileSize: UInt64(data.count), mimeType: "image/jpeg", content: data)
                    return ChatPreparedImage(outputURL: outputURL, packet: packet)
                }
            }
            let termGate = TerminatePrepGate(outputURL: delayedOutgoingURL)
            let termRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(locationManager: makeLocationManager()),
                transport: MockTransport(),
                userDefaults: defaults
            )
            let termVoice = ChatLiveVoiceCoordinator(
                context: termRuntime.chatViewModel,
                fileStore: fileStore,
                sweepsOnInit: false,
                asyncStartupSweep: false
            )
            termVoice.liveVoiceEnabled = { true }
            termRuntime.chatViewModel.liveVoiceCoordinator = termVoice
            termRuntime.chatViewModel.mediaTransferCoordinator = ChatMediaTransferCoordinator(
                context: termRuntime.chatViewModel,
                prepareImagePacket: { _ in try termGate.run() }
            )

            try await LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                let liveStart = try #require(VoiceBurstPacket(burstID: voiceBurstID, seq: 0, kind: .start(codec: .aacLC16kMono)))
                let liveFrame = try #require(VoiceBurstPacket(burstID: voiceBurstID, seq: 1, kind: .frames([Data(repeating: 0x22, count: 16)])))
                let peer = PeerID(str: "2233445566778899")
                termVoice.handlePublicVoiceFramePayload(from: peer, nickname: "Peer", payload: liveStart.encode(), timestamp: Date())
                termVoice.handlePublicVoiceFramePayload(from: peer, nickname: "Peer", payload: liveFrame.encode(), timestamp: Date())

                let voiceDir = try fileStore.incomingDirectory(subdirectory: "voicenotes/incoming")
                #expect(await TestHelpers.waitUntil({
                    let files = (try? FileManager.default.contentsOfDirectory(at: voiceDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    return files.contains { $0.lastPathComponent.hasPrefix(BLEIncomingFileStore.liveCapturePrefix) }
                }))

                termRuntime.chatViewModel.mediaTransferCoordinator.sendImage(from: terminateSourceURL)
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        termGate.started.wait()
                        continuation.resume()
                    }
                }
                Thread.detachNewThread {
                    Thread.sleep(forTimeInterval: 0.02)
                    termGate.release.signal()
                }

                termRuntime.applicationWillTerminate()
                #expect(termGate.hasFinished)
                #expect(!FileManager.default.fileExists(atPath: delayedOutgoingURL.path))
                let remainingVoice = (try? FileManager.default.contentsOfDirectory(at: voiceDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                #expect(remainingVoice.isEmpty)
                #expect(termRuntime.chatViewModel.activePublicVoiceTalker == nil)
            }
        }
    }

    nonisolated private static func makeRuntimeTestVoiceRecorder(
        coordinator: AudioSessionCoordinator,
        factory: any VoiceAudioRecorderCreating & Sendable,
        outputDirectory: URL
    ) -> VoiceRecorder {
        VoiceRecorder(
            sessionCoordinator: coordinator,
            recorderFactory: factory,
            permissionGranted: { true },
            paddingInterval: 0,
            outputDirectory: outputDirectory
        )
    }

    @MainActor
    @Test("AppRuntime cancels active and suspended outgoing voice captures on ephemeral terminate while preserving drafts and Everyday PTT channel")
    func applicationWillTerminateCancelsOutgoingVoiceCapturesBeforeWipe() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-voice-term-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-voice-term-\(UUID().uuidString)", isDirectory: true)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: mediaRoot)
            }

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { false }
            )
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults)

            final class RuntimeTestSession: SessionApplying, @unchecked Sendable {
                private let lock = NSLock()
                private let gate = DispatchSemaphore(value: 0)
                private let gateFirst: Bool
                private var gated = false
                private var _calls: [Bool] = []
                private var _didEnterGate = false

                init(gateFirst: Bool = false) { self.gateFirst = gateFirst }

                var calls: [Bool] { lock.withLock { _calls } }
                var didEnterGate: Bool { lock.withLock { _didEnterGate } }

                func setCategory(_ category: AudioSessionCoordinator.Category) throws {}

                func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
                    let shouldWait = lock.withLock { () -> Bool in
                        _calls.append(active)
                        guard active, gateFirst, !gated else { return false }
                        gated = true
                        _didEnterGate = true
                        return true
                    }
                    if shouldWait {
                        gate.wait()
                    }
                }

                func releaseGate() {
                    gate.signal()
                }
            }

            final class RuntimeTestRecorder: VoiceAudioRecording, @unchecked Sendable {
                private let lock = NSLock()
                private var _isRecording = false
                private var _stopCount = 0

                var isRecording: Bool { lock.withLock { _isRecording } }
                var stopCount: Int { lock.withLock { _stopCount } }

                func prepareToRecord() -> Bool { true }
                func record(forDuration duration: TimeInterval) -> Bool {
                    lock.withLock { _isRecording = true }
                    return true
                }
                func stop() {
                    lock.withLock {
                        _stopCount += 1
                        _isRecording = false
                    }
                }
            }

            final class RuntimeTestRecorderFactory: VoiceAudioRecorderCreating, @unchecked Sendable {
                private let lock = NSLock()
                private var _recorders: [RuntimeTestRecorder] = []
                private var _urls: [URL] = []

                var recorders: [RuntimeTestRecorder] { lock.withLock { _recorders } }
                var urls: [URL] { lock.withLock { _urls } }

                func makeRecorder(url: URL) throws -> any VoiceAudioRecording {
                    try Data([0x01]).write(to: url)
                    let recorder = RuntimeTestRecorder()
                    lock.withLock {
                        _recorders.append(recorder)
                        _urls.append(url)
                    }
                    return recorder
                }
            }

            @MainActor
            final class AutoGrantSession: VoiceCaptureSession {
                private let wrapped: VoiceCaptureSession
                var isLive: Bool { wrapped.isLive }
                init(_ wrapped: VoiceCaptureSession) { self.wrapped = wrapped }
                func requestPermission() async -> Bool { true }
                func start() async throws { try await wrapped.start() }
                func finish() async -> URL? { await wrapped.finish() }
                func cancel() async { await wrapped.cancel() }
                func panicCancelSynchronously() { wrapped.panicCancelSynchronously() }
            }

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(locationManager: makeLocationManager()),
                transport: MockTransport(),
                userDefaults: defaults
            )
            let outgoingVoiceDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                in: mediaRoot,
                subdirectory: "voicenotes/outgoing"
            )

            let draftModel = ComposerDraftModel()
            draftModel.replaceText("ram-only draft")

            let activeSession = RuntimeTestSession()
            let activeCoordinator = AudioSessionCoordinator(session: activeSession)
            let activeFactory = RuntimeTestRecorderFactory()
            let activeVoiceRecorder = Self.makeRuntimeTestVoiceRecorder(
                coordinator: activeCoordinator,
                factory: activeFactory,
                outputDirectory: outgoingVoiceDir
            )
            let activeVM = VoiceRecordingViewModel()
            activeVM.sessionProvider = { AutoGrantSession(VoiceNoteCaptureSession(recorder: activeVoiceRecorder)) }

            let suspendedSession = RuntimeTestSession(gateFirst: true)
            defer { suspendedSession.releaseGate() }
            let suspendedCoordinator = AudioSessionCoordinator(session: suspendedSession)
            let suspendedFactory = RuntimeTestRecorderFactory()
            let suspendedVoiceRecorder = Self.makeRuntimeTestVoiceRecorder(
                coordinator: suspendedCoordinator,
                factory: suspendedFactory,
                outputDirectory: outgoingVoiceDir
            )
            let suspendedVM = VoiceRecordingViewModel()
            suspendedVM.sessionProvider = { AutoGrantSession(VoiceNoteCaptureSession(recorder: suspendedVoiceRecorder)) }

            let secondWindowID = UUID()
            runtime.appChromeModel.setLocalMediaWipePreparation({ [weak activeVM] in
                ContentView.prepareForLocalMediaWipe(voiceRecordingVM: activeVM)
            }, id: draftModel.id)
            runtime.appChromeModel.setLocalMediaWipePreparation({ [weak suspendedVM] in
                ContentView.prepareForLocalMediaWipe(voiceRecordingVM: suspendedVM)
            }, id: secondWindowID)
            defer {
                runtime.appChromeModel.setLocalMediaWipePreparation(nil, id: draftModel.id)
                runtime.appChromeModel.setLocalMediaWipePreparation(nil, id: secondWindowID)
            }

            try await LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                activeVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
                #expect(await TestHelpers.waitUntil({
                    if case .recording = activeVM.state {
                        return activeFactory.recorders.count == 1
                    }
                    return false
                }))
                let runningRecorder = try #require(activeFactory.recorders.first)
                let activeURL = try #require(activeFactory.urls.first)
                #expect(FileManager.default.fileExists(atPath: activeURL.path))

                suspendedVM.start(shouldShow: true, target: .publicMesh, owner: ContentView.SystemPTTOwner.channel)
                #expect(await TestHelpers.waitUntil({ suspendedSession.didEnterGate }))
                #expect(suspendedVM.state == .preparing)

                #if os(iOS)
                let everydayPTTChannel = SystemPTTChannelInfo(
                    channelKey: "mesh.public",
                    displayName: "Nearby (#mesh)",
                    target: .publicMesh
                )
                SystemPTTChannelManager.shared.joinChannel(everydayPTTChannel)
                defer { SystemPTTChannelManager.shared.leaveCurrentChannel() }
                #expect(SystemPTTChannelManager.shared.isActive)
                #expect(SystemPTTChannelManager.shared.activeChannel == everydayPTTChannel)
                #endif

                runtime.applicationWillTerminate()
                #if os(iOS)
                #expect(SystemPTTChannelManager.shared.isActive)
                #expect(SystemPTTChannelManager.shared.activeChannel == everydayPTTChannel)
                SystemPTTChannelManager.shared.leaveCurrentChannel()
                #endif
                suspendedSession.releaseGate()
                await activeCoordinator.drain()
                await suspendedCoordinator.drain()

                #expect(runningRecorder.stopCount == 1)
                #expect(!runningRecorder.isRecording)
                #expect(!FileManager.default.fileExists(atPath: activeURL.path))
                #expect(activeVM.state == .idle)
                #expect(suspendedVM.state == .idle)
                #expect(await TestHelpers.waitUntil({
                    suspendedSession.calls == [true, false]
                }))
                #expect(suspendedFactory.recorders.isEmpty)
                let remaining = (try? FileManager.default.contentsOfDirectory(
                    at: outgoingVoiceDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                #expect(remaining.isEmpty)
                #expect(draftModel.messageText == "ram-only draft")
            }
        }
    }
}

private actor WakeAsyncGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { cont in
            continuations.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for cont in pending {
            cont.resume()
        }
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
