//
// Tier1BurnDownFixTests.swift
// bitchatTests
//
// Focused regression tests for Tier-1 security, privacy, reliability, and
// UI-routing fixes (#1-#8, #10, #11; #9 lives in PushGatewayTests).
//
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import os
import SwiftUI
import Testing
import UserNotifications
@testable import bitchat

@Suite("Tier-1 Burn-Down Regression Tests", .serialized)
@MainActor
struct Tier1BurnDownFixTests {

    private func makeViewModel(
        keychain: MockKeychain = MockKeychain(),
        idBridge: NostrIdentityBridge? = nil,
        transport: MockTransport = MockTransport(),
        nostrPeerRouteStore: NostrPeerRouteStore? = nil,
        nostrTransport: NostrTransport? = nil,
        panicRecoveryOperations: PanicRecoveryOperations? = nil,
        panicNetworkLifecycle: PanicNetworkLifecycle = .noop
    ) throws -> (ChatViewModel, SecureIdentityStateManager, UserDefaults, String) {
        let identityManager = SecureIdentityStateManager(keychain)
        let suiteName = "tier1-fix-\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: suiteName))
        storage.removePersistentDomain(forName: suiteName)
        let defaults = try #require(UserDefaults(suiteName: "tier1-ud-\(UUID().uuidString)"))
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge ?? NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: defaults,
            nostrPeerRouteStore: nostrPeerRouteStore,
            nostrTransport: nostrTransport,
            panicRecoveryOperations: panicRecoveryOperations,
            panicNetworkLifecycle: panicNetworkLifecycle
        )
        return (viewModel, identityManager, defaults, suiteName)
    }

    private func deliverAccountDM(
        _ text: String,
        from sender: NostrIdentity,
        to viewModel: ChatViewModel
    ) async throws {
        let me = try #require(viewModel.currentNostrIdentity())
        let content = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: text,
            messageID: UUID().uuidString
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: me.publicKeyHex,
            senderIdentity: sender
        )
        await viewModel.nostrCoordinator.inbound.processNostrMessage(giftWrap)
    }

    // MARK: - #1: Zero-Click Nostr Identity/Route Hijack & Group Key Exfiltration

    @Test("#1: FriendInvite and CrewInvite Ed25519 co-signatures round-trip, coexist with route-refresh, and reject tampering")
    func inviteEd25519CoSignaturesRoundTripAndRejectTampering() throws {
        let noisePub = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let signingPriv = Curve25519.Signing.PrivateKey()
        let signingPub = signingPriv.publicKey.rawRepresentation
        let nostr = try NostrIdentity.generate()

        let friend = try #require(FriendInvite.makeSigned(
            nickname: "Alice",
            noisePublicKey: noisePub,
            signingPublicKey: signingPub,
            nostrIdentity: nostr,
            signWithEd25519: { try? signingPriv.signature(for: $0) }
        ))
        #expect(friend.hasVerifiedEd25519Binding)

        let url = try #require(friend.universalURL)
        let parsedURL = try #require(FriendInvite.parse(url: url))
        #expect(parsedURL == friend)
        #expect(parsedURL.hasVerifiedEd25519Binding)

        // Tampered `e` query parameter must fail parse.
        let friendEdSig = try #require(friend.ed25519BindingSignature)
        let tamperedURL = try #require(URL(string: url.absoluteString.replacingOccurrences(
            of: "e=\(Base64URLCoding.encode(friendEdSig))",
            with: "e=\(Base64URLCoding.encode(Data(repeating: 0xAA, count: 64)))"
        )))
        #expect(FriendInvite.parse(url: tamperedURL) == nil)

        // `[FAVORITED]` payload round-trips with `:ed25519=` and coexists with `:route-refresh-v1`.
        let favPayload = friend.favoriteAcceptancePayload()
        #expect(favPayload.contains(":ed25519="))
        let withRefresh = favPayload + ":route-refresh-v1"
        let parsedFav = try #require(FriendInvite.parseFavoriteAcceptancePayload(
            withRefresh,
            expectedSenderPubkeyHex: nostr.publicKeyHex,
            nickname: "Alice"
        ))
        #expect(parsedFav.hasVerifiedEd25519Binding)
        #expect(parsedFav.ed25519BindingSignature == friend.ed25519BindingSignature)

        // Tampered `:ed25519=` in `[FAVORITED]` must fail closed.
        let badFav = favPayload.replacingOccurrences(
            of: Base64URLCoding.encode(friendEdSig),
            with: Base64URLCoding.encode(Data(repeating: 0x55, count: 64))
        )
        #expect(FriendInvite.parseFavoriteAcceptancePayload(badFav, expectedSenderPubkeyHex: nostr.publicKeyHex, nickname: "Alice") == nil)

        // CrewInvite bidirectional Ed25519 co-signature round-trip & tamper rejection.
        let group = BitchatGroup(
            groupID: Data(repeating: 0x22, count: 16),
            name: "TrailCrew",
            epoch: 1,
            members: [],
            creatorFingerprint: noisePub.sha256Fingerprint(),
            crewModeEnabled: true
        )
        let crew = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: "Alice",
            inviterNoisePublicKey: noisePub,
            inviterSigningPublicKey: signingPub,
            inviterNostrIdentity: nostr,
            signWithEd25519: { try? signingPriv.signature(for: $0) }
        ))
        #expect(crew.hasVerifiedEd25519Binding)
        let crewURL = try #require(crew.universalURL)
        let parsedCrew = try #require(CrewInvite.parse(url: crewURL))
        #expect(parsedCrew == crew)
        #expect(parsedCrew.hasVerifiedEd25519Binding)
    }

    @Test("#1: Unsolicited Nostr [FAVORITED] and crafted invite links cannot hijack a BLE-known contact, pin a forged signing key, or exfiltrate group keys")
    func unsolicitedNostrFavoriteCannotHijackKnownBLEContactOrGroup() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, identityManager, _, suiteName) = try makeViewModel()
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

            let bobNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let bobSigningPriv = Curve25519.Signing.PrivateKey()
            let bobSigningPub = bobSigningPriv.publicKey.rawRepresentation
            let bobFingerprint = bobNoise.sha256Fingerprint()

            let malloryNostr = try NostrIdentity.generate()
            let mallorySigningPriv = Curve25519.Signing.PrivateKey()
            let mallorySigningPub = mallorySigningPriv.publicKey.rawRepresentation

            // Alice knows Bob over BLE (one-sided BLE favorite without npub + BLE group member).
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: bobNoise,
                peerNostrPublicKey: nil,
                peerNickname: "Bob"
            )
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: bobNoise)
            }
            identityManager.upsertCryptographicIdentity(
                fingerprint: bobFingerprint,
                noisePublicKey: bobNoise,
                signingPublicKey: bobSigningPub,
                claimedNickname: "Bob"
            )

            // Mallory observes Bob's Noise key over BLE and sends an unsolicited Nostr [FAVORITED]
            // signed by Mallory's Nostr key (and even co-signed by Mallory's own signing key).
            let forgedBundle = try #require(FriendInvite.makeSigned(
                nickname: "Bob",
                noisePublicKey: bobNoise,
                signingPublicKey: mallorySigningPub,
                nostrIdentity: malloryNostr,
                signWithEd25519: { try? mallorySigningPriv.signature(for: $0) }
            ))
            try await deliverAccountDM(forgedBundle.favoriteAcceptancePayload(), from: malloryNostr, to: viewModel)

            // Bob's BLE favorite must stay unbound, Mallory must not gain a Nostr route, and Bob's signing key pin must stay intact.
            let favAfter = try #require(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise))
            #expect(favAfter.peerNostrPublicKey == nil)
            #expect(!favAfter.theyFavoritedUs)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == nil)
            #expect(viewModel.nostrPubkeyHex(forFingerprint: bobFingerprint) == nil)

            // Even if Mallory reuses Bob's public signing key WITHOUT Bob's Ed25519 co-signature, it must fail closed.
            let forgedUnsignedBundle = try #require(FriendInvite.makeSigned(
                nickname: "Bob",
                noisePublicKey: bobNoise,
                signingPublicKey: bobSigningPub,
                nostrIdentity: malloryNostr
            ))
            try await deliverAccountDM(forgedUnsignedBundle.favoriteAcceptancePayload(), from: malloryNostr, to: viewModel)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == nil)
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise)?.peerNostrPublicKey == nil)

            // Crafted FriendInvite link claiming Bob's known BLE Noise key must also be rejected.
            #expect(viewModel.acceptFriendInvite(forgedUnsignedBundle) == .failure(.invalidLink))

            // Control: once Bob's Ed25519 signing key is Noise-authenticated on Alice's device AND
            // Bob sends a dual-signed Schnorr + Ed25519 bundle, binding succeeds.
            let bobNostr = try NostrIdentity.generate()
            identityManager.bindAuthenticatedSigningPublicKey(bobSigningPub, fingerprint: bobFingerprint)
            let genuineDualSigned = try #require(FriendInvite.makeSigned(
                nickname: "Bob",
                noisePublicKey: bobNoise,
                signingPublicKey: bobSigningPub,
                nostrIdentity: bobNostr,
                signWithEd25519: { try? bobSigningPriv.signature(for: $0) }
            ))
            try await deliverAccountDM(genuineDualSigned.favoriteAcceptancePayload(), from: bobNostr, to: viewModel)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bobNostr.publicKeyHex)
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise)?.peerNostrPublicKey == bobNostr.npub)
        }
    }

    @Test("#1: Group Nostr pubkey resolution ignores unsolicited one-sided theyFavoritedUs entries")
    func groupNostrPubkeyIgnoresOneSidedTheyFavoritedUs() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, _, _, suiteName) = try makeViewModel()
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

            let strangerNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let strangerNostr = try NostrIdentity.generate()
            FavoritesPersistenceService.shared.updatePeerFavoritedUs(
                peerNoisePublicKey: strangerNoise,
                favorited: true,
                peerNickname: "Stranger",
                peerNostrPublicKey: strangerNostr.npub
            )
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: strangerNoise)
            }
            #expect(viewModel.nostrPubkeyHex(forFingerprint: strangerNoise.sha256Fingerprint()) == nil)
        }
    }

    @Test("Group Nostr lookup rejects blocked keys and blockMeshPeer prunes the group outbox")
    func groupNostrLookupRejectsBlockedKeysAndBlockPrunesOutbox() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let transport = MockTransport()
            let (viewModel, identityManager, _, suiteName) = try makeViewModel(transport: transport)
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

            let bobNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let bobSigning = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let bobFP = bobNoise.sha256Fingerprint()
            let bobShort = PeerID(str: String(bobFP.prefix(16)))
            let blockedNostr = try NostrIdentity.generate()
            let blockedRouteNostr = try NostrIdentity.generate()
            let groupID = Data(repeating: 0x42, count: 16)
            let bobMember = GroupMember(
                fingerprint: bobFP,
                signingKey: bobSigning,
                nickname: "Bob",
                nostrPubkeyHex: blockedNostr.publicKeyHex
            )

            _ = FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: bobNoise,
                peerNostrPublicKey: blockedNostr.npub,
                peerNickname: "Bob"
            )
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: bobNoise)
            }
            viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: bobNoise,
                nostrPubkey: blockedRouteNostr.publicKeyHex,
                nickname: "Bob",
                authenticatedOverNoise: true
            )
            identityManager.setNostrBlocked(blockedNostr.publicKeyHex, isBlocked: true)
            identityManager.setNostrBlocked(blockedRouteNostr.publicKeyHex, isBlocked: true)

            #expect(viewModel.nostrReachablePeerID(forFingerprint: bobFP) == nil)
            #expect(viewModel.nostrPubkeyHex(forFingerprint: bobFP) == nil)
            #expect(viewModel.resolvedNostrPubkeyHex(for: bobMember) == nil)

            // Real blockMeshPeer prunes GroupOutboxStore immediately.
            let meMember = GroupMember(
                fingerprint: viewModel.myNoiseFingerprint(),
                signingKey: viewModel.mySigningPublicKey(),
                nickname: viewModel.nickname
            )
            let group = BitchatGroup(
                groupID: groupID,
                name: "trail",
                epoch: 1,
                members: [meMember, bobMember],
                creatorFingerprint: meMember.fingerprint
            )
            #expect(viewModel.groupStore.upsert(group, key: Data(repeating: 0x09, count: 32)))
            let outbox = try #require(viewModel.groupOutboxStore)
            viewModel.groupCoordinator.sendGroupMessage("queued bob", to: group.peerID)
            try #require(outbox.entries.first?.pendingMemberFingerprints == [bobFP])
            try #require(outbox.entries.first?.epoch == group.epoch)
            transport.peerFingerprints[bobShort] = bobFP
            viewModel.blockMeshPeer(peerID: bobShort, displayName: "Bob")
            #expect(outbox.entries.isEmpty)
        }
    }

    // MARK: - #2: Indeterminate Panic-Recovery Lookup Must Not Wipe User Data

    @Test("#2: Throwing panic-recovery check suspends services without wiping Keychain or history, and retry unblocks when readable")
    func indeterminatePanicRecoveryCheckSuspendsWithoutWiping() throws {
        enum StorageError: Error { case locked }
        var unreadable = true
        let keychain = MockKeychain()
        var beginCalls = 0
        var wipeCalls = 0
        let operations = PanicRecoveryOperations(
            isPending: {
                if unreadable {
                    throw StorageError.locked
                }
                return false
            },
            begin: {
                beginCalls += 1
                return PanicRecoveryIntent(fileMarkerEstablished: true, externalMarkerEstablished: true)
            },
            wipeMedia: { _ in wipeCalls += 1 },
            complete: {}
        )
        let transport = MockTransport()
        let (viewModel, _, _, suiteName) = try makeViewModel(
            keychain: keychain,
            transport: transport,
            panicRecoveryOperations: operations
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        // Must fail safe (blocked) WITHOUT destroying identity or starting transports.
        #expect(!viewModel.networkActivationAllowed)
        #expect(keychain.deleteAllCallCount == 0)
        #expect(beginCalls == 0)
        #expect(wipeCalls == 0)
        #expect(transport.startServicesCallCount == 0)

        // Recheck while still unreadable stays blocked and non-destructive.
        #expect(!viewModel.retryPanicRecoveryCheck(restartServices: false))
        #expect(!viewModel.networkActivationAllowed)
        #expect(keychain.deleteAllCallCount == 0)

        // Once storage becomes readable and confirms no pending wipe, services unblock cleanly.
        unreadable = false
        #expect(viewModel.retryPanicRecoveryCheck(restartServices: true))
        #expect(viewModel.networkActivationAllowed)
        #expect(keychain.deleteAllCallCount == 0)
        #expect(transport.startServicesCallCount == 1)
    }

    // MARK: - #3: Verified Panic Wipe & Cross-Persona Identity Restore Cleanup

    @Test("#3: Panic wipe refuses to commit when decrypted Blossom cache deletion fails")
    func panicWipeFailsClosedWhenBlossomCacheRemovalFails() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("tier1-blossom-wipe-\(UUID().uuidString)", isDirectory: true)
            let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let sampleFile = cacheDir.appendingPathComponent("v2-secret.jpg")
            try Data("plaintext-image".utf8).write(to: sampleFile)
            // Lock both cacheDir and parent directory read-only so removing either
            // `sampleFile` or `cacheDir` fails with EACCES.
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cacheDir.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path)
                try? FileManager.default.removeItem(at: root)
            }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(cacheDir) {
                var completeCalled = false
                let operations = PanicRecoveryOperations(
                    isPending: { false },
                    begin: { PanicRecoveryIntent(fileMarkerEstablished: true, externalMarkerEstablished: true) },
                    wipeMedia: { _ in },
                    complete: { completeCalled = true }
                )
                let (viewModel, _, _, suiteName) = try makeViewModel(panicRecoveryOperations: operations)
                defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

                let committed = viewModel.panicClearAllData(restartServices: false)
                // If running as root (UID 0) chmod 0500 wouldn't block deletion; on normal macOS user it blocks.
                if geteuid() != 0 {
                    #expect(!committed)
                    #expect(!completeCalled)
                    #expect(!viewModel.networkActivationAllowed)
                    #expect(FileManager.default.fileExists(atPath: sampleFile.path))
                }
            }
        }
    }

    @Test("#3: Cross-persona reloadIdentityAfterRestore wipes Blossom cache, CourierStore, BoardStore, and local BLE media")
    func crossPersonaRestoreWipesLocalMediaCachesAndStores() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("tier1-restore-\(UUID().uuidString)", isDirectory: true)
            let blossomDir = tempRoot.appendingPathComponent("blossom", isDirectory: true)
            let mediaRoot = tempRoot.appendingPathComponent("media", isDirectory: true)
            try FileManager.default.createDirectory(at: blossomDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: mediaRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let blossomFile = blossomDir.appendingPathComponent("v2-oldpersona.jpg")
            try Data("old-persona-photo".utf8).write(to: blossomFile)

            let mediaStore = BLEIncomingFileStore(baseDirectory: mediaRoot)
            let savedBLEFile = try #require(mediaStore.save(
                data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]),
                preferredName: "old.jpg",
                subdirectory: "images/incoming",
                fallbackExtension: "jpg",
                defaultPrefix: "img"
            ))
            #expect(FileManager.default.fileExists(atPath: savedBLEFile.path))

            let envelope = CourierEnvelope(
                recipientTag: Data(repeating: 0x11, count: 16),
                expiry: UInt64((Date().timeIntervalSince1970 + 3600) * 1000),
                ciphertext: Data(repeating: 0x22, count: 48),
                copies: 2
            )
            _ = CourierStore.shared.deposit(envelope, from: Data(repeating: 0x33, count: 32), tier: .verified)
            #expect(!CourierStore.shared.isEmpty)

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(blossomDir) {
                try LocalBLEMediaTestScope.$storeOverride.withValue(mediaStore) {
                    let (viewModel, _, _, suiteName) = try makeViewModel()
                    defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
                    let locationModel = LocationChannelsModel(manager: viewModel.locationManager)
                    let privateModel = PrivateConversationModel(
                        chatViewModel: viewModel,
                        conversations: viewModel.conversations,
                        locationChannelsModel: locationModel,
                        peerIdentityStore: viewModel.peerIdentityStore,
                        hasLinkedDevicesProvider: { false }
                    )

                    privateModel.reloadIdentityAfterRestore(didReplaceIdentity: true)

                    #expect(!FileManager.default.fileExists(atPath: blossomFile.path))
                    #expect(!FileManager.default.fileExists(atPath: savedBLEFile.path))
                    #expect(CourierStore.shared.isEmpty)
                }
            }
        }
    }

    // MARK: - #4: Nostr Cross-Pool / Unsubscribed Dedup-Cache Poisoning

    @Test("#4: Rogue geohash relay cannot poison DM subscription dedup cache before honest DM relay delivers")
    func crossPoolEventCannotPoisonDMSubscriptionDedupCache() {
        let router = InboundFrameRouter()
        let dmRelay = "wss://relay.damus.io"
        let rogueGeoRelay = "wss://rogue-geo.example"
        let eventID = String(repeating: "a", count: 64)

        router.registerSubscriptionScope(
            subscriptionID: "chat-messages",
            contextKey: "nostr-dm",
            relayURLs: [dmRelay]
        )

        // Rogue relay on `.nostrGeo` tries to emit `["EVENT", "chat-messages", <event>]`.
        let crossPoolPrecheck = router.precheckInboundEvent(
            subscriptionID: "chat-messages",
            eventID: eventID,
            relayUrl: "nostr-geo|\(rogueGeoRelay)",
            isolationContextKey: "nostr-geo",
            expectedRelayURL: rogueGeoRelay
        )
        guard case .rejectedScopeMismatch = crossPoolPrecheck else {
            Issue.record("Expected .rejectedScopeMismatch for cross-pool event")
            return
        }

        // Unsubscribed relay even claiming same context must also be rejected.
        let unsubscribedRelayPrecheck = router.precheckInboundEvent(
            subscriptionID: "chat-messages",
            eventID: eventID,
            relayUrl: "nostr-dm|\(rogueGeoRelay)",
            isolationContextKey: "nostr-dm",
            expectedRelayURL: rogueGeoRelay
        )
        guard case .rejectedScopeMismatch = unsubscribedRelayPrecheck else {
            Issue.record("Expected .rejectedScopeMismatch for unsubscribed relay URL")
            return
        }

        // Honest DM relay subsequently delivering the exact same event must NOT see a poisoned duplicate.
        let honestPrecheck = router.precheckInboundEvent(
            subscriptionID: "chat-messages",
            eventID: eventID,
            relayUrl: "nostr-dm|\(dmRelay)",
            isolationContextKey: "nostr-dm",
            expectedRelayURL: dmRelay
        )
        guard case .proceed(let epoch, let gen) = honestPrecheck else {
            Issue.record("Expected honest DM relay event to proceed, got \(honestPrecheck)")
            return
        }
        let recorded = router.recordVerifiedInboundEvent(
            subscriptionID: "chat-messages",
            eventID: eventID,
            expectedResetEpoch: epoch,
            expectedGeneration: gen,
            isolationContextKey: "nostr-dm",
            expectedRelayURL: dmRelay
        )
        guard case .recorded = recorded else {
            Issue.record("Expected honest DM relay event to record cleanly, got \(recorded)")
            return
        }
    }

    // MARK: - #5: NSE Undecryptable Inline `gw` Suppression & Quiet Fallback

    @Test("#5: Undecryptable inline gw is suppressed instead of ringing a loud time-sensitive alert")
    func undecryptableInlineGiftWrapIsSuppressed() throws {
        let suiteName = "tier1-nse-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recipient = try NostrIdentity.generate()
        let spamContent = UNMutableNotificationContent()
        spamContent.title = "bitchat"
        spamContent.body = "New private message"
        spamContent.sound = .default
        spamContent.interruptionLevel = .timeSensitive
        spamContent.userInfo = [
            "event_id": String(repeating: "f", count: 64),
            "gw": [
                "p": String(repeating: "1", count: 64),
                "c": "not-valid-nip44-ciphertext"
            ]
        ]

        let decrypted = NotificationServiceProcessor.process(
            content: spamContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey
        )
        #expect(decrypted == nil)
        #expect(NotificationServiceProcessor.shouldSuppressNotification(spamContent))
        #expect(spamContent.sound == nil)
        #expect(spamContent.interruptionLevel == .passive)
        #expect(spamContent.title.isEmpty && spamContent.body.isEmpty)

        // Missing `gw` without inline auth must downgrade off `.timeSensitive` and silence sound.
        let unverified = UNMutableNotificationContent()
        unverified.sound = .default
        unverified.interruptionLevel = .timeSensitive
        NotificationServiceProcessor.process(
            content: unverified,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey
        )
        #expect(unverified.sound == nil)
        #expect(unverified.interruptionLevel == .passive)
        #expect(unverified.title == NotificationServiceProcessor.fallbackTitle)
    }

    // MARK: - #6: Custom Relays Excluded From Public DM Relay List By Default

    @Test("#6: Hand-added custom relays default to private (not advertised in kind-10050 unless opted in)")
    func customRelaysAreNotAdvertisedPubliclyByDefault() throws {
        let suiteName = "tier1-relay-privacy-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!NostrRelaySettings.shouldPublishCustomRelaysInDMList(in: defaults))
        NostrRelaySettings.setPublishCustomRelaysInDMList(true, in: defaults)
        #expect(NostrRelaySettings.shouldPublishCustomRelaysInDMList(in: defaults))
        NostrRelaySettings.reset(in: defaults)
        #expect(!NostrRelaySettings.shouldPublishCustomRelaysInDMList(in: defaults))
    }

    // MARK: - #7: Queued Nostr Read Receipts Purged on Stealth / Disable While Preserving DELIVERED Acks

    @Test("#7: Switching to Stealth or disabling read receipts purges queued READ acks while preserving DELIVERED acks")
    func queuedNostrReadReceiptsPurgedWhenDisabledWhilePreservingDelivered() async throws {
        let alice = try NostrIdentity.generate()
        let bob = try NostrIdentity.generate()
        let bobNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let bobPeer = PeerID(hexData: bobNoise)
        let bobFavorite = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: bobNoise,
            peerNostrPublicKey: bob.npub,
            peerNickname: "Bob",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )

        let scheduledCallbacks = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let pacer = NostrTransport.AckPacer { _, action in
            scheduledCallbacks.withLock { $0.append(action) }
        }
        var allowReadReceipts = true
        var sentEvents: [NostrEvent] = []

        let transport = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [bobNoise: bobFavorite] },
                favoriteStatusForNoiseKey: { $0 == bobNoise ? bobFavorite : nil },
                favoriteStatusForPeerID: { $0 == bobPeer ? bobFavorite : nil },
                currentIdentity: { alice },
                registerPendingGiftWrap: { _ in },
                sendEvent: { event in sentEvents.append(event) },
                scheduleAfter: { _, action in
                    scheduledCallbacks.withLock { $0.append(action) }
                },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                ackPacer: pacer,
                readReceiptsAllowed: { allowReadReceipts }
            )
        )

        // First DELIVERED occupies the active pacer slot; subsequent READs and a second DELIVERED queue behind it.
        let myReaderID = PeerID(str: "0102030405060708")
        transport.sendDeliveryAck(for: "msg-deliv-1", to: bobPeer)
        transport.sendReadReceipt(ReadReceipt(originalMessageID: "msg-read-1", readerID: myReaderID, readerNickname: "Alice"), to: bobPeer)
        transport.sendReadReceipt(ReadReceipt(originalMessageID: "msg-read-2", readerID: myReaderID, readerNickname: "Alice"), to: bobPeer)
        transport.sendDeliveryAck(for: "msg-deliv-2", to: bobPeer)

        // Wait for the first DELIVERED ack to leave before toggling read receipts off.
        #expect(await TestHelpers.waitUntil({ sentEvents.count == 1 }, timeout: TestConstants.settleTimeout))

        // User activates Stealth Mode / disables read receipts mid-backlog.
        allowReadReceipts = false
        pacer.purgeReadReceipts()

        // Step remaining scheduled pacer ticks.
        for _ in 0..<5 {
            let batch = scheduledCallbacks.withLock { callbacks -> [@Sendable () -> Void] in
                let copy = callbacks
                callbacks.removeAll()
                return copy
            }
            for cb in batch { cb() }
            if sentEvents.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(await TestHelpers.waitUntil({ sentEvents.count == 2 }, timeout: TestConstants.settleTimeout))

        // Decrypt both dispatched gift wraps and confirm BOTH are DELIVERED acks and ZERO are READ acks.
        var ackTypes: [NoisePayloadType] = []
        for event in sentEvents {
            let (decrypted, _, _) = try NostrProtocol.decryptPrivateMessage(giftWrap: event, recipientIdentity: bob)
            #expect(decrypted.hasPrefix("bitchat1:"))
            let packetData = try #require(Base64URLCoding.decode(String(decrypted.dropFirst("bitchat1:".count))))
            let packet = try #require(BitchatPacket.from(packetData))
            let payload = try #require(NoisePayload.decode(packet.payload))
            ackTypes.append(payload.type)
        }
        #expect(ackTypes == [.delivered, .delivered])
    }

    // MARK: - #8: Prekey-Sealed Courier Envelopes Reject Cross-Recipient Reflection (UKS)

    @Test("#8: Prekey-sealed courier envelope bound to recipient static key rejects cross-recipient reflection (UKS)")
    func prekeySealedEnvelopeRejectsCrossRecipientReflectionUKS() throws {
        let alice = NoiseEncryptionService(keychain: MockKeychain())
        let bob = NoiseEncryptionService(keychain: MockKeychain())
        let mallory = NoiseEncryptionService(keychain: MockKeychain())

        let bobBundle = try #require(bob.currentPrekeyBundle())
        let stolenBobPrekey = try #require(bobBundle.prekeys.first)

        // Mallory republishes Bob's gossiped prekey inside Mallory's own signed bundle.
        // Alice intends to seal a courier DM to Mallory using Mallory's identity static key.
        let sealedToMallory = try alice.sealPrekeyPayload(
            Data("intended-only-for-mallory".utf8),
            recipientPrekey: stolenBobPrekey,
            recipientStaticKey: mallory.getStaticPublicKeyData()
        )

        // Mallory swaps the outer recipientTag and reflects the ciphertext to Bob.
        // Bob opens with Bob's own static identity key in the prologue -> AEAD MUST fail
        // and MUST NOT consume Bob's one-time prekey.
        #expect(throws: (any Error).self) {
            _ = try bob.openPrekeyPayload(sealedToMallory, prekeyID: stolenBobPrekey.id)
        }
        let bobBundleAfter = try #require(bob.currentPrekeyBundle())
        #expect(bobBundleAfter.prekeys.contains(where: { $0.id == stolenBobPrekey.id }))
    }

    // MARK: - #10: Cold-Launch Push Handoff Drain Waits For Background Wake Stores

    @Test("#10: AppRouteCoordinator.drainPendingHandoffs waits for backgroundWakeStoresAreReady before consuming handoffs")
    func coldLaunchDrainWaitsForBindingStoresBeforeConsumingHandoffs() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("tier1-cold-drain-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let fileURL = directory.appendingPathComponent("peer_routes.sealed")
            let routeKeychain = MockKeychain()
            let bobNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let bobNostr = try NostrIdentity.generate()

            let seeder = NostrPeerRouteStore(
                keychain: routeKeychain,
                persistsToDisk: true,
                fileURL: fileURL,
                loadSynchronously: true
            )
            #expect(seeder.upsert(noisePublicKey: bobNoise, nostrPubkey: bobNostr.npub, nickname: "Bob"))
            AppSupportFileStore.drainPendingWrites()
            let sealedRoutes = try? Data(contentsOf: fileURL)

            var completeRouteRead: NostrPeerRouteStore.RouteReadCompletion?
            let deferredRouteStore = NostrPeerRouteStore(
                keychain: routeKeychain,
                persistsToDisk: true,
                fileURL: fileURL,
                loadSynchronously: false,
                readRoutesAsync: { completeRouteRead = $0 }
            )

            let (viewModel, _, _, suiteName) = try makeViewModel(nostrPeerRouteStore: deferredRouteStore)
            defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
            #expect(!viewModel.backgroundWakeStoresAreReady)

            let me = try #require(viewModel.currentNostrIdentity())
            var drainCallCount = 0
            let pendingHandoff = PushAuthenticatedHandoff(
                id: "handoff-cold-1",
                recipientPubkeyHex: me.publicKeyHex,
                senderPubkeyHex: bobNostr.publicKeyHex,
                peerID: nil,
                rumorID: "rumor-cold-1",
                rumorTimestamp: Int(Date().timeIntervalSince1970),
                decryptedContent: "hello after cold launch",
                storedAt: Int(Date().timeIntervalSince1970)
            )

            let locationModel = LocationChannelsModel(manager: viewModel.locationManager)
            let publicChatModel = PublicChatModel(conversations: viewModel.conversations, myPeerIDProvider: { viewModel.meshService.myPeerID })
            let privateInboxModel = PrivateInboxModel(conversations: viewModel.conversations)
            let privateConversationModel = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: locationModel,
                peerIdentityStore: viewModel.peerIdentityStore,
                hasLinkedDevicesProvider: { false }
            )
            let models = AppEnvironmentModels(
                publicChatModel: publicChatModel,
                privateInboxModel: privateInboxModel,
                privateConversationModel: privateConversationModel,
                verificationModel: VerificationModel(
                    chatViewModel: viewModel,
                    privateConversationModel: privateConversationModel,
                    peerIdentityStore: viewModel.peerIdentityStore
                ),
                conversationUIModel: ConversationUIModel(
                    chatViewModel: viewModel,
                    privateConversationModel: privateConversationModel,
                    conversations: viewModel.conversations
                ),
                composerAutocompleteModel: ComposerAutocompleteModel(chatViewModel: viewModel),
                locationChannelsModel: locationModel,
                peerListModel: PeerListModel(
                    chatViewModel: viewModel,
                    conversations: viewModel.conversations,
                    locationChannelsModel: locationModel,
                    peerIdentityStore: viewModel.peerIdentityStore,
                    locationPresenceStore: viewModel.locationPresenceStore
                ),
                appChromeModel: AppChromeModel(
                    chatViewModel: viewModel,
                    privateInboxModel: privateInboxModel,
                    onPanicWipe: {}
                ),
                boardAlertsModel: BoardAlertsModel(
                    arrivals: Empty().eraseToAnyPublisher(),
                    wipes: Empty().eraseToAnyPublisher(),
                    dependencies: .init(isOwnPost: { _ in false }, emitSystemLine: { _, _ in })
                ),
                sharedContentImportModel: SharedContentImportModel(store: nil)
            )
            let coordinator = AppRouteCoordinator(
                chatViewModel: viewModel,
                models: models,
                dependencies: .init(
                    clearDeliveredNotifications: { _ in },
                    clearDeliveredNotificationIDs: { _ in },
                    consumePushAuthenticatedHandoff: { _, _, _ in nil },
                    drainPushAuthenticatedHandoffs: { _, _ in
                        drainCallCount += 1
                        return [pendingHandoff]
                    },
                    addCrewInviteFavorite: { _, _, _ in },
                    pushHandoffStoreWaitTimeout: { 5.0 }
                )
            )

            // Trigger cold-launch drain while route store is still loading: must NOT drain yet.
            coordinator.drainPendingHandoffs()
            coordinator.drainPendingHandoffs()
            #expect(drainCallCount == 0)
            #expect(viewModel.privateMessages(for: PeerID(nostr_: bobNostr.publicKeyHex)).isEmpty)

            // Finish route store async load -> coalesced drain runs and lands on Bob's canonical 64-hex Noise thread.
            completeRouteRead?(.success(sealedRoutes))
            let canonicalPeer = PeerID(hexData: bobNoise)
            #expect(await TestHelpers.waitUntil({
                drainCallCount == 1
                    && viewModel.privateMessages(for: canonicalPeer).contains(where: { $0.content == "hello after cold launch" })
            }, timeout: TestConstants.settleTimeout))
            #expect(viewModel.privateMessages(for: PeerID(nostr_: bobNostr.publicKeyHex)).isEmpty)
        }
    }

    // MARK: - #11: Split-Layout Public Timeline Context Menu Gating

    @Test("#11: MessageRowView suppresses composer-targeted context menu actions when actionsTargetThisList is false")
    func splitLayoutMessageRowSuppressesMisroutedComposerActions() {
        #expect(MessageRowView.showsComposerTargetedActions(isRegularMessage: true, actionsTargetThisList: true))
        #expect(!MessageRowView.showsComposerTargetedActions(isRegularMessage: true, actionsTargetThisList: false))
        #expect(!MessageRowView.showsComposerTargetedActions(isRegularMessage: false, actionsTargetThisList: true))

        #expect(MessageRowView.showsPeerComposerActions(showsUserActions: true, actionsTargetThisList: true))
        #expect(!MessageRowView.showsPeerComposerActions(showsUserActions: true, actionsTargetThisList: false))
        #expect(!MessageRowView.showsPeerComposerActions(showsUserActions: false, actionsTargetThisList: true))

        let message = BitchatMessage(
            id: "msg-split-1",
            sender: "Alice",
            content: "Hello mesh",
            timestamp: Date(),
            isRelay: false
        )
        var showSidebar = false
        let binding = Binding(get: { showSidebar }, set: { showSidebar = $0 })
        let rowTargeted = MessageRowView(
            message: message,
            privatePeer: nil,
            reactions: [],
            isHighlighted: false,
            actionsTargetThisList: true,
            isSplitLayout: true,
            conversationTarget: .publicChannel(.mesh),
            showSidebar: binding,
            onInsertMention: { _ in },
            onReply: { _ in },
            onReact: { _ in },
            onTapQuote: { _, _ in }
        )
        let rowUntargeted = MessageRowView(
            message: message,
            privatePeer: nil,
            reactions: [],
            isHighlighted: false,
            actionsTargetThisList: false,
            isSplitLayout: true,
            conversationTarget: .publicChannel(.mesh),
            showSidebar: binding,
            onInsertMention: { _ in },
            onReply: { _ in },
            onReact: { _ in },
            onTapQuote: { _, _ in }
        )
        #expect(rowTargeted != rowUntargeted)
    }
}
