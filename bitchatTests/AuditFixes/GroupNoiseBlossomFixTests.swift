//
// GroupNoiseBlossomFixTests.swift
// bitchatTests
//
// Regression tests for security/protocol audit fixes:
// - H1 (#27-C-H1): GroupStatePayload.memberRouting v3 signature enforcement,
//   verified-only 1:1 Nostr route export/attribution, and zero-click internet gate
// - M4 (#27-C-M1): Stealth/ephemeral RAM-only Blossom media & ChaChaPoly GroupStore
//   encryption + legacy migration + tap-to-load for stranger DMs
// - M5 (#27-C-M2): NoiseSessionManager >32B handshake drop guard on established sessions
// - M8 (#18-M2): Canonical NIP-01 SHA-256 verification & computation for NIP-17 kind-14 rumors
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitNostrCore
import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("Audit Fixes — Groups, Noise, Blossom & NIP-17")
struct GroupNoiseBlossomFixTests {

    // MARK: - Helpers

    private struct MemberFixture {
        let noisePrivateKey: Curve25519.KeyAgreement.PrivateKey
        let signingPrivateKey: Curve25519.Signing.PrivateKey
        let nickname: String

        init(nickname: String) {
            self.noisePrivateKey = Curve25519.KeyAgreement.PrivateKey()
            self.signingPrivateKey = Curve25519.Signing.PrivateKey()
            self.nickname = nickname
        }

        var noisePublicKey: Data { noisePrivateKey.publicKey.rawRepresentation }
        var signingPublicKey: Data { signingPrivateKey.publicKey.rawRepresentation }
        var fingerprint: String { noisePublicKey.sha256Fingerprint() }
        var shortPeerID: PeerID { PeerID(str: String(fingerprint.prefix(16))) }
        var fullPeerID: PeerID { PeerID(hexData: noisePublicKey) }

        func makeGroupMember(nostrPubkeyHex: String? = nil) -> GroupMember {
            GroupMember(
                fingerprint: fingerprint,
                signingKey: signingPublicKey,
                nickname: nickname,
                nostrPubkeyHex: nostrPubkeyHex
            )
        }

        func sign(_ data: Data) -> Data? {
            try? signingPrivateKey.signature(for: data)
        }
    }

    @MainActor
    private func makeIsolatedChatViewModel() -> (ChatViewModel, SecureIdentityStateManager, MockTransport, UserDefaults, String) {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let transport = MockTransport()
        let suiteName = "audit-group-sec-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults
        )
        return (vm, identityManager, transport, defaults, suiteName)
    }

    // MARK: - H1 (#27-C-H1): GroupStatePayload TLV 0x08 & 1:1 Nostr Hijack Lockdown

    @Test("H1: GroupStatePayload drops TLV 0x08 (memberRouting) without signatureV3 and rejects a mismatched one")
    func groupStatePayloadMemberRoutingRequiresValidSignatureV3() throws {
        let creator = MemberFixture(nickname: "creator")
        let alice = MemberFixture(nickname: "alice")
        let aliceNostr = try NostrIdentity.generate()
        let attackerNostr = try NostrIdentity.generate()

        let groupID = Data((0..<16).map(UInt8.init))
        let groupKey = Data(repeating: 0x44, count: 32)
        let groupWithRouting = BitchatGroup(
            groupID: groupID,
            name: "ops",
            epoch: 1,
            members: [
                creator.makeGroupMember(),
                alice.makeGroupMember(nostrPubkeyHex: aliceNostr.publicKeyHex)
            ],
            creatorFingerprint: creator.fingerprint
        )

        let validPayload = try #require(GroupStatePayload.makeSigned(
            group: groupWithRouting,
            key: groupKey,
            sign: creator.sign
        ))
        let validBytes = try #require(validPayload.encode())
        let decodedValid = try #require(GroupStatePayload.decode(validBytes))
        #expect(decodedValid.verifyCreatorSignature())

        // 1. Strip TLV 0x0C (signatureV3) from wire bytes while keeping valid TLV 0x07 (v1 signature) and TLV 0x08:
        //    this is also what v2.0.0 and v2.1.0 admins send. Decode drops the unsigned routing and
        //    keeps the state, so TLV 0x08 is never trusted without a v3 signature.
        let fields = try #require(GroupTLV.parse(validBytes))
        var strippedBytes = Data()
        for (type, value) in fields where type != 0x0C {
            try GroupTLV.put(type, value, into: &strippedBytes)
        }
        let strippedState = try #require(GroupStatePayload.decode(strippedBytes))
        #expect(strippedState.members.allSatisfy { $0.nostrPubkeyHex == nil })
        #expect(strippedState.verifyCreatorSignature())

        // 2. Direct in-memory construction with member nostrPubkeyHex and signatureV3 == nil
        //    must also fail verifyCreatorSignature() and verifyAuthorizedSignature().
        let downgradedInMemory = GroupStatePayload(
            groupID: validPayload.groupID,
            name: validPayload.name,
            key: validPayload.key,
            epoch: validPayload.epoch,
            members: validPayload.members,
            creatorFingerprint: validPayload.creatorFingerprint,
            signature: validPayload.signature,
            signatureV3: nil
        )
        #expect(!downgradedInMemory.verifyCreatorSignature())
        #expect(!downgradedInMemory.verifyAuthorizedSignature(
            authorizedAdmins: [creator.fingerprint],
            pinnedSignerSigningKey: creator.signingPublicKey
        ))

        // 3. Swapping memberRouting in TLV 0x08 while keeping v1 signature valid fails signatureV3.
        let tamperedMembers = [
            creator.makeGroupMember(),
            alice.makeGroupMember(nostrPubkeyHex: attackerNostr.publicKeyHex)
        ]
        let tamperedPayload = GroupStatePayload(
            groupID: validPayload.groupID,
            name: validPayload.name,
            key: validPayload.key,
            epoch: validPayload.epoch,
            members: tamperedMembers,
            creatorFingerprint: validPayload.creatorFingerprint,
            signature: validPayload.signature,
            signatureV3: validPayload.signatureV3
        )
        #expect(!tamperedPayload.verifyCreatorSignature())
    }

    @Test("H1: Unsolicited BLE groupInvite cannot poison 1:1 Nostr routing, spoof inbound DMs, or force internet activation")
    @MainActor
    func unsolicitedGroupInviteCannotHijack1To1DMsOrActivateInternet() throws {
        let (victimVM, identityManager, victimTransport, defaults, suiteName) = makeIsolatedChatViewModel()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let victimFP = victimTransport.noiseIdentityFingerprint()
        let victimMember = GroupMember(
            fingerprint: victimFP,
            signingKey: victimTransport.noiseSigningPublicKeyData(),
            nickname: "victim"
        )

        // Alice is a QR-verified BLE-only contact on Victim's device (no prior Nostr key).
        let alice = MemberFixture(nickname: "Alice")
        identityManager.upsertCryptographicIdentity(
            fingerprint: alice.fingerprint,
            noisePublicKey: alice.noisePublicKey,
            signingPublicKey: alice.signingPublicKey,
            claimedNickname: "Alice"
        )
        identityManager.setVerified(fingerprint: alice.fingerprint, verified: true)

        // Eve is an unblocked nearby BLE peer with two attacker-controlled Nostr keys.
        let eve = MemberFixture(nickname: "Eve")
        let eveNostr1 = try NostrIdentity.generate()
        let eveNostr2 = try NostrIdentity.generate()
        victimTransport.peerFingerprints[eve.shortPeerID] = eve.fingerprint
        identityManager.upsertCryptographicIdentity(
            fingerprint: eve.fingerprint,
            noisePublicKey: eve.noisePublicKey,
            signingPublicKey: eve.signingPublicKey,
            claimedNickname: "Eve"
        )

        // Attack 1: Eve sends a v3-signed BLE groupInvite naming Alice with Eve's PK_Nostr_Eve2.
        let poisonGroupID = Data((10..<26).map(UInt8.init))
        let poisonKey = Data(repeating: 0x91, count: 32)
        let poisonGroup = BitchatGroup(
            groupID: poisonGroupID,
            name: "eve-invite",
            epoch: 1,
            members: [
                eve.makeGroupMember(nostrPubkeyHex: eveNostr1.publicKeyHex),
                alice.makeGroupMember(nostrPubkeyHex: eveNostr2.publicKeyHex),
                victimMember
            ],
            creatorFingerprint: eve.fingerprint
        )
        let inviteBytes = try #require(GroupStatePayload.makeSigned(
            group: poisonGroup,
            key: poisonKey,
            sign: eve.sign
        )?.encode())

        victimVM.groupCoordinator.handleGroupInvitePayload(from: eve.shortPeerID, payload: inviteBytes)
        #expect(victimVM.groupStore.group(withID: poisonGroupID) != nil)

        // Outbound 1:1 DM routing MUST NOT contain PK_Nostr_Eve2 for Alice (or PK_Nostr_Eve1 for Eve).
        let exportedRoutes = victimVM.computedDirectNostrRoutes()
        #expect(exportedRoutes[alice.fullPeerID] == nil)
        #expect(exportedRoutes[alice.shortPeerID] == nil)
        #expect(exportedRoutes.isEmpty)
        #expect(!victimVM.hasDirectNostrRoute(for: alice.fullPeerID))
        #expect(!victimVM.hasDirectNostrRoute(for: alice.shortPeerID))
        #expect(victimVM.groupNostrShortPeerIDs().isEmpty)

        // Inbound 1:1 DM attribution MUST NOT map PK_Nostr_Eve2 to Alice's verified PeerID.
        #expect(victimVM.hybridAccountDMConversationKey(forNostrPubkey: eveNostr2.publicKeyHex) == nil)
        #expect(victimVM.hybridAccountDMConversationKey(forNostrPubkey: eveNostr1.publicKeyHex) == nil)

        // Zero-click BLE groupInvite from stranger Eve MUST NOT trigger Nostr/Tor internet activation.
        #expect(!victimVM.shouldActivateHybridNostr(forRoutes: exportedRoutes))

        // Attack 2: Eve creates a second group pairing Alice's Noise fingerprint with Eve's fake
        // Ed25519 signing key and sends a 0x25 group message carrying a SignedNostrBinding.
        let fakeSigningEve = MemberFixture(nickname: "FakeAlice")
        let fakeSigningGroupID = Data((30..<46).map(UInt8.init))
        let fakeGroup = BitchatGroup(
            groupID: fakeSigningGroupID,
            name: "eve-repin-attempt",
            epoch: 1,
            members: [
                eve.makeGroupMember(),
                GroupMember(
                    fingerprint: alice.fingerprint,
                    signingKey: fakeSigningEve.signingPublicKey,
                    nickname: "Alice"
                ),
                victimMember
            ],
            creatorFingerprint: eve.fingerprint
        )
        let fakeInviteBytes = try #require(GroupStatePayload.makeSigned(
            group: fakeGroup,
            key: poisonKey,
            sign: eve.sign
        )?.encode())
        victimVM.groupCoordinator.handleGroupInvitePayload(from: eve.shortPeerID, payload: fakeInviteBytes)

        let fakeBinding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: fakeSigningEve.signingPublicKey,
            nostrIdentity: eveNostr2,
            signWithEd25519: fakeSigningEve.sign
        ))
        let forgedMsgPayload = try GroupCrypto.sealMessage(
            content: "binding under fake signing key",
            messageID: "forged-bind-msg",
            senderNickname: "Alice",
            senderSigningKey: fakeSigningEve.signingPublicKey,
            senderNostrBinding: fakeBinding,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: fakeSigningGroupID,
            epoch: 1,
            key: poisonKey,
            sign: fakeSigningEve.sign
        )
        victimVM.groupCoordinator.handleGroupMessagePayload(forgedMsgPayload, timestamp: Date())

        // Because fakeSigningEve.signingPublicKey != Alice's pinned Ed25519 key in identityManager,
        // 1:1 DM routing and inbound attribution for Alice STILL remain completely untainted!
        #expect(victimVM.computedDirectNostrRoutes()[alice.fullPeerID] == nil)
        #expect(victimVM.hybridAccountDMConversationKey(forNostrPubkey: eveNostr2.publicKeyHex) == nil)

        // Legitimate path: when REAL Alice sends a 0x25 group message in the first group with
        // her genuine Ed25519 + Schnorr SignedNostrBinding, it supersedes Eve's bogus TLV 0x08
        // hint and enables verified 1:1 routing/attribution for Alice!
        let realAliceNostr = try NostrIdentity.generate()
        let realAliceBinding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: alice.signingPublicKey,
            nostrIdentity: realAliceNostr,
            signWithEd25519: alice.sign
        ))
        let realAliceMsg = try GroupCrypto.sealMessage(
            content: "real alice here",
            messageID: "real-alice-msg-1",
            senderNickname: "Alice",
            senderSigningKey: alice.signingPublicKey,
            senderNostrBinding: realAliceBinding,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: poisonGroupID,
            epoch: 1,
            key: poisonKey,
            sign: alice.sign
        )
        victimVM.groupCoordinator.handleGroupMessagePayload(realAliceMsg, timestamp: Date())

        let verifiedRoutes = victimVM.computedDirectNostrRoutes()
        #expect(verifiedRoutes[alice.fullPeerID] == realAliceNostr.publicKeyHex.lowercased())
        #expect(verifiedRoutes[alice.shortPeerID] == realAliceNostr.publicKeyHex.lowercased())
        #expect(victimVM.hybridAccountDMConversationKey(forNostrPubkey: realAliceNostr.publicKeyHex) == alice.fullPeerID)
        #expect(victimVM.hybridAccountDMConversationKey(forNostrPubkey: eveNostr2.publicKeyHex) == nil)
    }

    @Test("Media auto-load and Nostr start trust the sender of a group invite, not the creator it names")
    @MainActor
    func groupTrustComesFromTheInviteSenderNotTheNamedCreator() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let stranger = MemberFixture(nickname: "stranger")
            let favorite = MemberFixture(nickname: "favorite")
            let routed = MemberFixture(nickname: "routed")
            let blocked = MemberFixture(nickname: "blocked")
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: favorite.noisePublicKey,
                peerNickname: favorite.nickname
            )
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: favorite.noisePublicKey) }
            let routedNostr = try NostrIdentity.generate()

            // Receives one invite on a new device. `creator == nil` names the
            // receiver as the creator.
            @MainActor func receiveInvite(
                from sender: MemberFixture,
                namingCreator creator: MemberFixture?
            ) throws -> (loadsMedia: Bool, startsNostr: Bool) {
                let (vm, identityManager, transport, defaults, suiteName) = makeIsolatedChatViewModel()
                defer { defaults.removePersistentDomain(forName: suiteName) }
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                transport.peerFingerprints[sender.shortPeerID] = sender.fingerprint
                identityManager.setBlocked(blocked.fingerprint, isBlocked: true)
                try #require(vm.nostrPeerRouteStore.upsert(
                    noisePublicKey: routed.noisePublicKey,
                    nostrPubkey: routedNostr.npub,
                    nickname: routed.nickname
                ))
                let me = GroupMember(
                    fingerprint: vm.myNoiseFingerprint(),
                    signingKey: transport.noiseSigningPublicKeyData(),
                    nickname: "me"
                )
                let creatorFingerprint = creator?.fingerprint ?? me.fingerprint
                var members = [sender.makeGroupMember(), me]
                if let creator, creator.fingerprint != sender.fingerprint {
                    members.append(creator.makeGroupMember())
                }
                let group = BitchatGroup(
                    groupID: Data(repeating: 0x5D, count: BitchatGroup.groupIDLength),
                    name: "invite",
                    epoch: 1,
                    members: members,
                    creatorFingerprint: creatorFingerprint,
                    adminFingerprints: [creatorFingerprint, sender.fingerprint]
                )
                let payload = try #require(GroupStatePayload.makeSigned(
                    group: group,
                    key: Data(repeating: 0x11, count: BitchatGroup.keyLength),
                    signerFingerprint: sender.fingerprint,
                    sign: sender.sign
                )?.encode())
                vm.groupCoordinator.handleGroupInvitePayload(from: sender.shortPeerID, payload: payload)
                let stored = try #require(vm.groupStore.group(withID: group.groupID))
                #expect(stored.creatorFingerprint == creatorFingerprint)
                return (vm.isTrustedRemoteMediaPeer(stored.peerID), vm.shouldActivateHybridNostr(forRoutes: [:]))
            }

            // A stranger gets no trust, whoever the invite names as creator.
            for creator in [stranger, nil, favorite, routed] {
                let result = try receiveInvite(from: stranger, namingCreator: creator)
                #expect(!result.loadsMedia, "creator: \(creator?.nickname ?? "me")")
                #expect(!result.startsNostr, "creator: \(creator?.nickname ?? "me")")
            }

            // A trusted sender gives trust, also as a co-admin of a stranger's group.
            for creator in [favorite, stranger] {
                let result = try receiveInvite(from: favorite, namingCreator: creator)
                #expect(result.loadsMedia, "creator: \(creator.nickname)")
                #expect(result.startsNostr, "creator: \(creator.nickname)")
            }
            let fromRouted = try receiveInvite(from: routed, namingCreator: routed)
            #expect(!fromRouted.loadsMedia)
            #expect(fromRouted.startsNostr)

            // A blocked creator still stops the Nostr start.
            #expect(try !receiveInvite(from: favorite, namingCreator: blocked).startsNostr)
        }
    }

    @Test("nostrReachablePeerID, trusted inviter, and meshFingerprint enforce blocks, Stealth, and live sessions")
    @MainActor
    func nostrReachablePeerIDAndMeshFingerprintEnforceBlocksStealthAndSessions() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (vm, identityManager, transport, defaults, suiteName) = makeIsolatedChatViewModel()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            PrivacyModeSettings.setMode(.everyday, in: defaults)

            let mutual = MemberFixture(nickname: "mutual")
            let mutualNostr = try NostrIdentity.generate()
            let alternateMutualNostr = try NostrIdentity.generate()
            let bleFav = MemberFixture(nickname: "blefav")
            let bleFavRouteNostr = try NostrIdentity.generate()
            let routed = MemberFixture(nickname: "routed")
            let routedNostr = try NostrIdentity.generate()
            let oneSidedFavNostr = try NostrIdentity.generate()

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: mutual.noisePublicKey,
                peerNostrPublicKey: mutualNostr.npub,
                peerNickname: mutual.nickname
            )
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: bleFav.noisePublicKey,
                peerNickname: bleFav.nickname
            )
            FavoritesPersistenceService.shared.updatePeerFavoritedUs(
                peerNoisePublicKey: routed.noisePublicKey,
                favorited: true,
                peerNickname: routed.nickname,
                peerNostrPublicKey: oneSidedFavNostr.npub
            )
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: mutual.noisePublicKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: bleFav.noisePublicKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: routed.noisePublicKey)
            }

            try #require(vm.nostrPeerRouteStore.upsert(
                noisePublicKey: mutual.noisePublicKey,
                nostrPubkey: alternateMutualNostr.npub,
                nickname: mutual.nickname
            ))
            try #require(vm.nostrPeerRouteStore.upsert(
                noisePublicKey: bleFav.noisePublicKey,
                nostrPubkey: bleFavRouteNostr.npub,
                nickname: bleFav.nickname
            ))
            try #require(vm.nostrPeerRouteStore.upsert(
                noisePublicKey: routed.noisePublicKey,
                nostrPubkey: routedNostr.npub,
                nickname: routed.nickname
            ))

            #expect(vm.nostrReachablePeerID(forFingerprint: mutual.fingerprint) != nil)
            #expect(vm.nostrReachablePeerID(forFingerprint: routed.fingerprint) != nil)
            #expect(vm.isTrustedGroupInviter(bleFav.fingerprint))
            #expect(vm.isTrustedGroupInviter(routed.fingerprint))

            // Blocking a BLE-only favorite's separate Nostr route revokes inviter trust.
            identityManager.setNostrBlocked(bleFavRouteNostr.publicKeyHex, isBlocked: true)
            #expect(!vm.isTrustedGroupInviter(bleFav.fingerprint))
            identityManager.setNostrBlocked(bleFavRouteNostr.publicKeyHex, isBlocked: false)
            #expect(vm.isTrustedGroupInviter(bleFav.fingerprint))

            // Blocking a one-sided incoming favorite's Nostr pubkey revokes an alternate route's trust too.
            identityManager.setNostrBlocked(oneSidedFavNostr.publicKeyHex, isBlocked: true)
            #expect(vm.nostrReachablePeerID(forFingerprint: routed.fingerprint) == nil)
            #expect(!vm.isTrustedGroupInviter(routed.fingerprint))
            identityManager.setNostrBlocked(oneSidedFavNostr.publicKeyHex, isBlocked: false)
            #expect(vm.nostrReachablePeerID(forFingerprint: routed.fingerprint) != nil)
            #expect(vm.isTrustedGroupInviter(routed.fingerprint))

            // Blocking either the Noise fingerprint, favorite pubkey, or alternate route pubkey cuts off mutual.
            identityManager.setBlocked(mutual.fingerprint, isBlocked: true)
            #expect(vm.nostrReachablePeerID(forFingerprint: mutual.fingerprint) == nil)
            #expect(!vm.isTrustedGroupInviter(mutual.fingerprint))
            identityManager.setBlocked(mutual.fingerprint, isBlocked: false)
            identityManager.setNostrBlocked(mutualNostr.publicKeyHex, isBlocked: true)
            #expect(vm.nostrReachablePeerID(forFingerprint: mutual.fingerprint) == nil)
            #expect(!vm.isTrustedGroupInviter(mutual.fingerprint))
            identityManager.setNostrBlocked(mutualNostr.publicKeyHex, isBlocked: false)
            identityManager.setNostrBlocked(alternateMutualNostr.publicKeyHex, isBlocked: true)
            #expect(vm.nostrReachablePeerID(forFingerprint: mutual.fingerprint) == nil)
            #expect(!vm.isTrustedGroupInviter(mutual.fingerprint))
            identityManager.setNostrBlocked(alternateMutualNostr.publicKeyHex, isBlocked: false)
            #expect(vm.nostrReachablePeerID(forFingerprint: mutual.fingerprint) != nil)
            #expect(vm.isTrustedGroupInviter(mutual.fingerprint))

            // Stealth Mode suppresses in-memory Nostr contact routes while keeping mutual favorites.
            PrivacyModeSettings.setMode(.stealth, in: defaults)
            #expect(vm.nostrReachablePeerID(forFingerprint: routed.fingerprint) == nil)
            #expect(!vm.isTrustedGroupInviter(routed.fingerprint))
            #expect(vm.nostrReachablePeerID(forFingerprint: mutual.fingerprint) != nil)
            #expect(vm.isTrustedGroupInviter(bleFav.fingerprint))

            // Pre-announce Noise sessions still resolve meshFingerprint before BLE announce lands,
            // while full 64-hex Noise keys resolve to their own fingerprint even on short-ID collision.
            transport.peerSessionPublicKeys[routed.shortPeerID] = routed.noisePublicKey
            #expect(vm.meshFingerprint(for: routed.shortPeerID) == routed.fingerprint)
            let collidingFullPeer = PeerID(hexData: mutual.noisePublicKey)
            transport.peerSessionPublicKeys[collidingFullPeer.toShort()] = routed.noisePublicKey
            #expect(vm.meshFingerprint(for: collidingFullPeer) == mutual.fingerprint)
        }
    }

    // MARK: - M4 (#27-C-M1): Stealth/Ephemeral Media & Encrypted GroupStore

    @Test("M4: BlossomMediaService never writes decrypted plaintext to disk in Stealth Mode or ephemeral chats")
    @MainActor
    func blossomEncryptedMediaStaysRAMOnlyInStealthAndEphemeralModes() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("audit-blossom-cache-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let suiteName = "audit-blossom-stealth-\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suiteName)!
                defer { defaults.removePersistentDomain(forName: suiteName) }
                defaults.set("https://blossom.example.com", forKey: BlossomMediaService.serverURLKey)

                let secretBytes = try TestAudioFixtures.makeM4A()
                let sealed = try EncryptedRemoteMedia.seal(plaintext: secretBytes)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://cdn.example.com/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "secret.m4a",
                    s: secretBytes.count
                )
                BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                defer { BlossomMediaService.removeCachedDecryptedFile(for: descriptor) }

                let service = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in (sealed.ciphertext, 200) },
                        now: { Date() }
                    )
                )

                // 1. Everyday Mode + Ephemeral chat (`allowDiskCache: false`, matching DisappearingTimer.ephemeral):
                //    must return plaintext in RAM without writing to Library/Caches/bitchat-encrypted-media/.
                let (ephemeralPlain, ephemeralURL) = try await service.downloadAndDecryptData(descriptor, allowDiskCache: false)
                #expect(ephemeralPlain == secretBytes)
                #expect(ephemeralURL == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                BlossomMediaService.clearEphemeralPlaintext(for: descriptor)

                // 2. Stealth Mode (`persistPrivateHistory == false`):
                //    even `allowDiskCache: true`, `precacheDecryptedFile`, and `downloadAndDecryptBlob`
                //    must NEVER write plaintext to disk.
                defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
                defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)

                #expect(BlossomMediaService.precacheDecryptedFile(
                    plaintext: secretBytes,
                    descriptor: descriptor,
                    defaults: defaults
                ) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                BlossomMediaService.clearEphemeralPlaintext(for: descriptor)

                let (stealthPlain, stealthURL) = try await service.downloadAndDecryptData(descriptor, allowDiskCache: true)
                #expect(stealthPlain == secretBytes)
                #expect(stealthURL == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)

                await #expect(throws: BlossomMediaError.diskCacheDisabled) {
                    _ = try await service.downloadAndDecryptBlob(descriptor)
                }
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)

                // Panic wipe clears the in-memory ephemeral buffer too.
                service.resetForPanic()
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: descriptor) == nil)
            }
        }
    }

    @Test("M4: GroupStore encrypts groups.json with ChaCha20-Poly1305, migrates legacy plaintext, and stays RAM-only in Stealth Mode")
    @MainActor
    func groupStoreChaChaPolyEncryptionMigrationAndStealthRAMOnly() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-groupstore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "audit-groupstore-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notificationCenter = NotificationCenter()

        // 1. Everyday Mode: on-disk `groups.json` is ChaCha20-Poly1305 sealed (no plaintext leak).
        let everydayURL = tempDir.appendingPathComponent("everyday/groups.json")
        let keychain = MockKeychain()
        let creator = GroupMember(
            fingerprint: Data(repeating: 0xA1, count: 32).hexEncodedString(),
            signingKey: Data(repeating: 0xB2, count: 32),
            nickname: "SecretFounder",
            nostrPubkeyHex: String(repeating: "c3", count: 32)
        )

        let createdGroup: BitchatGroup
        do {
            let store = GroupStore(
                keychain: keychain,
                fileURL: everydayURL,
                defaults: defaults,
                notificationCenter: notificationCenter
            )
            createdGroup = try #require(store.createGroup(named: "TopSecretCell", creator: creator))
        }
        AppSupportFileStore.drainPendingWrites()

        let rawOnDisk = try Data(contentsOf: everydayURL)
        #expect(rawOnDisk.starts(with: Data("BCGS1\0".utf8)))
        #expect(rawOnDisk.range(of: Data("TopSecretCell".utf8)) == nil)
        #expect(rawOnDisk.range(of: Data("SecretFounder".utf8)) == nil)
        #expect(rawOnDisk.range(of: Data(String(repeating: "c3", count: 32).utf8)) == nil)

        let reloaded = GroupStore(
            keychain: keychain,
            fileURL: everydayURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(reloaded.groups == [createdGroup])

        // 2. Legacy plaintext `groups.json` migrates seamlessly to sealed ciphertext on load.
        let legacyURL = tempDir.appendingPathComponent("legacy/groups.json")
        try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyKeychain = MockKeychain()
        let legacyGroup = BitchatGroup(
            groupID: Data(repeating: 0x55, count: 16),
            name: "LegacyPlainGroup",
            epoch: 2,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        #expect(legacyKeychain.saveIdentityKey(
            Data(repeating: 0x77, count: 32),
            forKey: "groupKey-\(legacyGroup.groupID.hexEncodedString())"
        ))
        try JSONEncoder().encode([legacyGroup]).write(to: legacyURL)
        let legacyPlainText = try #require(String(data: Data(contentsOf: legacyURL), encoding: .utf8))
        #expect(legacyPlainText.contains("LegacyPlainGroup"))

        let migratedStore = GroupStore(
            keychain: legacyKeychain,
            fileURL: legacyURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        AppSupportFileStore.drainPendingWrites()
        #expect(migratedStore.groups == [legacyGroup])
        let postMigrationBytes = try Data(contentsOf: legacyURL)
        #expect(postMigrationBytes.starts(with: Data("BCGS1\0".utf8)))
        #expect(postMigrationBytes.range(of: Data("LegacyPlainGroup".utf8)) == nil)

        // 3. Stealth Mode: groups stay strictly RAM-only without writing to disk or Keychain,
        //    and switching Everyday -> Stealth scrubs existing on-disk files.
        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)

        let stealthURL = tempDir.appendingPathComponent("stealth/groups.json")
        let stealthKeychain = MockKeychain()
        let stealthStore = GroupStore(
            keychain: stealthKeychain,
            fileURL: stealthURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        let ramGroup = try #require(stealthStore.createGroup(named: "EphemeralOps", creator: creator))
        AppSupportFileStore.drainPendingWrites()
        #expect(stealthStore.group(withID: ramGroup.groupID) == ramGroup)
        #expect(stealthStore.key(forGroupID: ramGroup.groupID)?.count == 32)
        #expect(!FileManager.default.fileExists(atPath: stealthURL.path))
        #expect(stealthKeychain.getIdentityKey(forKey: "groupKey-\(ramGroup.groupID.hexEncodedString())") == nil)

        // Fresh launch after exit in Stealth Mode retains nothing.
        let restartedStealth = GroupStore(
            keychain: stealthKeychain,
            fileURL: stealthURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(restartedStealth.groups.isEmpty)
    }

    @Test("Codex P1: Legacy plaintext group migration preserves legacy file when encryption key creation fails (sync and async)")
    @MainActor
    func legacyPlaintextGroupMigrationPreservesLegacyFileOnKeyCreationFailure() async throws {
        let suiteName = "group-store-migration-recovery-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(true, forKey: PrivacyModeSettings.persistHistoryKey)

        let notificationCenter = NotificationCenter()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("group-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let creator = GroupMember(
            fingerprint: String(repeating: "aa", count: 32),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: "Founder",
            nostrPubkeyHex: String(repeating: "bb", count: 32)
        )
        let legacyGroup = BitchatGroup(
            groupID: Data(repeating: 0x66, count: 16),
            name: "DurableLegacyGroup",
            epoch: 3,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        let encodedLegacy = try JSONEncoder().encode([legacyGroup])

        for loadSynchronously in [true, false] {
            let modeDir = tempDir.appendingPathComponent(loadSynchronously ? "sync" : "async", isDirectory: true)
            try FileManager.default.createDirectory(at: modeDir, withIntermediateDirectories: true)
            let legacyURL = modeDir.appendingPathComponent("groups.json")
            try encodedLegacy.write(to: legacyURL)

            let keychain = MockKeychain()
            #expect(keychain.saveIdentityKey(
                Data(repeating: 0x88, count: 32),
                forKey: "groupKey-\(legacyGroup.groupID.hexEncodedString())"
            ))
            // Simulate keychain save failure when creating the sealed store encryption key.
            keychain.simulatedSaveError = .otherError(-25308)

            let firstAttempt = GroupStore(
                keychain: keychain,
                fileURL: legacyURL,
                defaults: defaults,
                notificationCenter: notificationCenter,
                loadSynchronously: loadSynchronously
            )
            let loadedFirst = await TestHelpers.waitUntil(
                { firstAttempt.groups == [legacyGroup] },
                timeout: TestConstants.settleTimeout
            )
            #expect(loadedFirst)
            AppSupportFileStore.drainPendingWrites()

            // Legacy plaintext file MUST remain intact on disk since sealed replacement was not committed.
            #expect(FileManager.default.fileExists(atPath: legacyURL.path))
            let preservedBytes = try Data(contentsOf: legacyURL)
            #expect(preservedBytes == encodedLegacy)

            // Also simulate a disk write failure (read-only directory) after keychain recovers:
            // atomic replacement fails, and the legacy plaintext file MUST remain intact.
            keychain.simulatedSaveError = nil
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: modeDir.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: modeDir.path)
            }
            let failedWriteAttempt = GroupStore(
                keychain: keychain,
                fileURL: legacyURL,
                defaults: defaults,
                notificationCenter: notificationCenter,
                loadSynchronously: loadSynchronously
            )
            let loadedWriteFail = await TestHelpers.waitUntil(
                { failedWriteAttempt.groups == [legacyGroup] },
                timeout: TestConstants.settleTimeout
            )
            #expect(loadedWriteFail)
            AppSupportFileStore.drainPendingWrites()
            #expect(FileManager.default.fileExists(atPath: legacyURL.path))
            #expect(try Data(contentsOf: legacyURL) == encodedLegacy)

            // Once the directory is writable again, a fresh launch restores the legacy group
            // and atomically commits the sealed replacement.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: modeDir.path)
            let recovered = GroupStore(
                keychain: keychain,
                fileURL: legacyURL,
                defaults: defaults,
                notificationCenter: notificationCenter,
                loadSynchronously: loadSynchronously
            )
            let loadedRecovered = await TestHelpers.waitUntil(
                { recovered.groups == [legacyGroup] },
                timeout: TestConstants.settleTimeout
            )
            #expect(loadedRecovered)
            AppSupportFileStore.drainPendingWrites()

            let sealedBytes = try Data(contentsOf: legacyURL)
            #expect(sealedBytes.starts(with: Data("BCGS1\0".utf8)))
            #expect(sealedBytes.range(of: Data("DurableLegacyGroup".utf8)) == nil)
        }
    }

    // MARK: - M5 (#27-C-M2): NoiseSessionManager >32B Handshake Drop Guard

    @Test("M5: Established Noise session drops >32-byte unauthenticated handshake frames without quarantining or freezing outbound sends")
    func noiseEstablishedSessionDropsOversizedHandshakeFramesWithoutQuarantine() throws {
        let alice = NoiseEncryptionService(keychain: MockKeychain())
        let bob = NoiseEncryptionService(keychain: MockKeychain())
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobPeerID = PeerID(publicKey: bob.getStaticPublicKeyData())

        let m1 = try alice.initiateHandshake(with: bobPeerID)
        let m2 = try #require(try bob.processHandshakeMessage(from: alicePeerID, message: m1))
        let m3 = try #require(try alice.processHandshakeMessage(from: bobPeerID, message: m2))
        _ = try bob.processHandshakeMessage(from: alicePeerID, message: m3)
        #expect(bob.hasEstablishedSession(with: alicePeerID))

        // Craft spoofed >32-byte handshake frames (including a valid X25519 ephemeral point + payload,
        // 64-byte XX msg3 size, and 96-byte XX msg2 size).
        let spoofInitiator = NoiseHandshakeState(
            role: .initiator,
            pattern: .XX,
            keychain: MockKeychain()
        )
        let spoofed33ByteFrame = try spoofInitiator.writeMessage(payload: Data([0xFF]))
        #expect(spoofed33ByteFrame.count == 33)

        for bogusFrame in [
            spoofed33ByteFrame,
            Data(repeating: 0x42, count: 64),
            Data(repeating: 0x99, count: 96),
            Data(repeating: 0xAB, count: 512)
        ] {
            let response = try bob.processHandshakeMessage(from: alicePeerID, message: bogusFrame)
            #expect(response == nil)
            // Must NOT quarantine or pause outbound encryption!
            #expect(bob.hasEstablishedSession(with: alicePeerID))
            let outboundCipher = try bob.encrypt(Data("outbound still live".utf8), for: alicePeerID)
            #expect(try alice.decrypt(outboundCipher, from: bobPeerID) == Data("outbound still live".utf8))
        }

        // Genuine 32-byte Noise XX message 1 still triggers reconnect quarantine as designed.
        let mallory = NoiseEncryptionService(keychain: MockKeychain())
        let genuine32BInitiation = try mallory.initiateHandshake(with: bobPeerID)
        #expect(genuine32BInitiation.count == NoiseSecurityConstants.xxInitialMessageSize)
        let quarantineResponse = try bob.processHandshakeMessage(from: alicePeerID, message: genuine32BInitiation)
        #expect(quarantineResponse != nil)
        #expect(!bob.hasEstablishedSession(with: alicePeerID))
    }

    // MARK: - M8 (#18-M2): Canonical NIP-01 SHA-256 Rumor ID Verification & Dedup

    private func wrapCustomNIP17RumorJSON(
        _ rumorJSON: String,
        senderIdentity: NostrIdentity,
        recipientPubkeyHex: String
    ) throws -> NostrEvent {
        let senderKey = try senderIdentity.schnorrSigningKey()
        let recipientData = try #require(Data(hexString: recipientPubkeyHex))
        let sealConvKey = try NIP44v2.conversationKey(
            privateKey: senderKey.dataRepresentation,
            peerXOnlyPublicKey: recipientData
        )
        let sealCiphertext = try NIP44v2.encrypt(plaintext: rumorJSON, conversationKey: sealConvKey)
        let seal = try NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .seal,
            tags: [],
            content: sealCiphertext
        ).sign(with: senderKey)

        let wrapKey = try BitSecp256k1.SchnorrPrivateKey()
        let wrapConvKey = try NIP44v2.conversationKey(
            privateKey: wrapKey.dataRepresentation,
            peerXOnlyPublicKey: recipientData
        )
        let wrapCiphertext = try NIP44v2.encrypt(plaintext: try seal.jsonString(), conversationKey: wrapConvKey)
        return try NostrEvent(
            pubkey: wrapKey.xonlyPublicKey.hexEncodedString(),
            createdAt: Date(),
            kind: .giftWrap,
            tags: [["p", recipientPubkeyHex]],
            content: wrapCiphertext
        ).sign(with: wrapKey)
    }

    @Test("M8: NIP-17 kind-14 rumors reject forged rumor.id and compute canonical NIP-01 SHA-256 when id is omitted")
    @MainActor
    func nip17InnerRumorVerifiesCanonicalIDAndDeduplicatesOmittedIDRewraps() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let nowUnix = Int(Date().timeIntervalSince1970)
        let tags = [["p", recipient.publicKeyHex]]
        let content = "hello from external nip17 client"

        let expectedCanonicalRumor = try NostrEvent(
            from: [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": NostrProtocol.EventKind.dm.rawValue,
                "tags": tags,
                "content": content
            ]
        ).withComputedEventId()

        // 1. Forged 64-hex rumor.id != canonical NIP-01 SHA-256 MUST be rejected.
        let forgedRumorDict: [String: Any] = [
            "id": String(repeating: "f", count: 64),
            "pubkey": sender.publicKeyHex,
            "created_at": nowUnix,
            "kind": NostrProtocol.EventKind.dm.rawValue,
            "tags": tags,
            "content": content
        ]
        let forgedJSON = try #require(
            String(data: JSONSerialization.data(withJSONObject: forgedRumorDict), encoding: .utf8)
        )
        let forgedWrap = try wrapCustomNIP17RumorJSON(
            forgedJSON,
            senderIdentity: sender,
            recipientPubkeyHex: recipient.publicKeyHex
        )
        #expect(throws: NostrError.self) {
            _ = try NostrProtocol.decryptPrivateMessageDetailed(
                giftWrap: forgedWrap,
                recipientIdentity: recipient
            )
        }

        // 2. External NIP-17 client omitting `"id"` entirely, wrapped TWICE in distinct outer
        //    gift wraps (simulating multi-relay / sender retry re-wraps): both decrypt to the
        //    exact same canonical NIP-01 SHA-256 rumorID (never outer giftWrap.id).
        let omittedIDDict: [String: Any] = [
            "pubkey": sender.publicKeyHex,
            "created_at": nowUnix,
            "kind": NostrProtocol.EventKind.dm.rawValue,
            "tags": tags,
            "content": content
        ]
        let omittedJSON = try #require(
            String(data: JSONSerialization.data(withJSONObject: omittedIDDict), encoding: .utf8)
        )
        let wrapA = try wrapCustomNIP17RumorJSON(
            omittedJSON,
            senderIdentity: sender,
            recipientPubkeyHex: recipient.publicKeyHex
        )
        let wrapB = try wrapCustomNIP17RumorJSON(
            omittedJSON,
            senderIdentity: sender,
            recipientPubkeyHex: recipient.publicKeyHex
        )
        #expect(wrapA.id != wrapB.id)

        let openedA = try NostrProtocol.decryptPrivateMessageDetailed(giftWrap: wrapA, recipientIdentity: recipient)
        let openedB = try NostrProtocol.decryptPrivateMessageDetailed(giftWrap: wrapB, recipientIdentity: recipient)
        #expect(openedA.rumorID == expectedCanonicalRumor.id)
        #expect(openedB.rumorID == expectedCanonicalRumor.id)

        // End-to-end through NostrInboundPipeline -> ChatViewModel: the second re-wrap
        // deduplicates cleanly against the first so only ONE message lands in the DM thread!
        let (recipientVM, _, _, defaults, suiteName) = makeIsolatedChatViewModel()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let captureCtx = RumorPipelineCaptureContext(accountIdentity: recipient)
        let pipeline = NostrInboundPipeline(
            context: captureCtx,
            presence: GeoPresenceTracker(context: captureCtx),
            peerInteropStore: NostrPeerInteropStore()
        )
        await pipeline.processNostrMessage(forgedWrap)
        #expect(captureCtx.deliveredIDs.isEmpty)

        await pipeline.processNostrMessage(wrapA)
        await pipeline.processNostrMessage(wrapB)
        #expect(captureCtx.deliveredIDs == [expectedCanonicalRumor.id, expectedCanonicalRumor.id])
        _ = recipientVM
    }
}

@MainActor
private final class RumorPipelineCaptureContext: NostrInboundPipelineContext, GeoPresenceContext {
    var currentGeohash: String?
    var activeChannel: ChannelID = .mesh
    var lastGeoNotificationAt: [String: Date] = [:]
    var geoNicknames: [String: String] = [:]
    var teleportedGeoCount: Int { 0 }
    var spamFilter = SpamFilter()

    let accountIdentity: NostrIdentity
    var processedEvents: Set<String> = []
    var deliveredIDs: [String] = []

    init(accountIdentity: NostrIdentity) {
        self.accountIdentity = accountIdentity
    }

    func hasProcessedNostrEvent(_ eventID: String) -> Bool { processedEvents.contains(eventID) }
    func recordProcessedNostrEvent(_ eventID: String) { processedEvents.insert(eventID) }
    func recordProcessedEphemeralNostrEvent(_ eventID: String) { processedEvents.insert(eventID) }
    func deriveNostrIdentity(forGeohash _: String) throws -> NostrIdentity { accountIdentity }
    func currentNostrIdentity() -> NostrIdentity? { accountIdentity }
    func isNostrBlocked(pubkeyHexLowercased _: String) -> Bool { false }
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String { String(pubkeyHex.prefix(8)) }
    func favoriteNoiseKey(forNostrPubkey _: String) -> Data? { nil }
    func setGeoNickname(_: String, forPubkey _: String) {}
    func registerNostrKeyMapping(_: String, for _: PeerID) {}
    @discardableResult func recordGeoParticipant(pubkeyHex _: String, seenAt _: Date) -> Bool { true }
    func recordGeoParticipant(pubkeyHex _: String, geohash _: String, seenAt _: Date) {}
    func geoParticipantCount(for _: String) -> Int { 0 }
    func markGeoTeleported(_: String) {}
    @discardableResult func appendGeohashMessageIfAbsent(_: BitchatMessage, toGeohash _: String) -> Bool { true }
    func notifyGeohashActivity(geohash _: String, bodyPreview _: String) {}
    @discardableResult func handlePublicMessage(_: BitchatMessage) -> Bool { true }
    func checkForMentions(_: BitchatMessage) {}
    func sendHapticFeedback(for _: BitchatMessage) {}
    func parseMentions(from _: String) -> [String] { [] }
    func handlePrivateMessage(_: NoisePayload, senderPubkey _: String, convKey _: PeerID, id _: NostrIdentity, messageTimestamp _: Date) {}
    func handleDelivered(_: NoisePayload, senderPubkey _: String, convKey _: PeerID) {}
    func handleReadReceipt(_: NoisePayload, senderPubkey _: String, convKey _: PeerID) {}
    func handleStandardNIP17Message(
        messageID: String,
        content _: String,
        senderPubkey _: String,
        convKey _: PeerID,
        id _: NostrIdentity,
        messageTimestamp _: Date,
        isSelfCopy _: Bool,
        giftWrapID _: String?
    ) {
        deliveredIDs.append(messageID)
    }
}
