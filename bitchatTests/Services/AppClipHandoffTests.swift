//
// AppClipHandoffTests.swift
// bitchatTests
//
// Verifies NearbyMeshInvite URL parsing/sizing, ChaCha20-Poly1305 sealed
// App Clip handoff storage, fresh-install import (without clobbering existing
// full-app keys or tripping 1.x legacy Stealth migration), and panic/reinstall
// keychain cleanup coverage for `chat.bitchat.clip`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Security
import Testing
@testable import bitchat

struct AppClipHandoffTests {
    @Test
    func nearbyMeshInviteBareURLFitsAppClipCodeAndNTAG213() throws {
        let bare = NearbyMeshInvite.bareUniversalURL
        #expect(bare.absoluteString == "https://bitchat.free/nearby")
        #expect(bare.absoluteString.count == 27)
        #expect(NearbyMeshInvite.parse(url: bare) == NearbyMeshInvite(inviterPeerID: nil))
    }

    @Test
    func nearbyMeshInviteParsesPeerHintFromQueryAndFragment() throws {
        let peerID = PeerID(str: "0123456789abcdef")
        let invite = NearbyMeshInvite(inviterPeerID: peerID)
        #expect(invite.universalURL.absoluteString == "https://bitchat.free/nearby?p=0123456789abcdef")
        #expect(invite.universalURL.absoluteString.count == 46)
        #expect(NearbyMeshInvite.parse(url: invite.universalURL) == invite)
        #expect(NearbyMeshInvite.parse(url: invite.customSchemeURL) == invite)

        let wwwURL = try #require(URL(string: "https://www.bitchat.free/nearby/#p=0123456789ABCDEF"))
        #expect(NearbyMeshInvite.parse(url: wwwURL) == invite)

        // Malformed hint is ignored safely instead of crashing or injecting bad IDs.
        let malformedHint = try #require(URL(string: "https://bitchat.free/nearby?p=not-hex"))
        #expect(NearbyMeshInvite.parse(url: malformedHint) == NearbyMeshInvite(inviterPeerID: nil))

        // Cleartext HTTP is rejected.
        let insecure = try #require(URL(string: "http://bitchat.free/nearby"))
        #expect(NearbyMeshInvite.parse(url: insecure) == nil)
    }

    @Test
    func handoffStoreSealsOpensConsumesAndRejectsTampering() throws {
        let suiteName = "bitchat.tests.appclip.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keyStore = InMemoryAppClipHandoffKeyStore(scope: suiteName)
        let store = AppClipHandoffStore(defaults: defaults, keyStore: keyStore)

        let noiseKey = Curve25519.KeyAgreement.PrivateKey()
        let signingKey = Curve25519.Signing.PrivateKey()
        let peerNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let peerSigning = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let nostrKey = try BitSecp256k1.SchnorrPrivateKey().dataRepresentation

        let payload = AppClipHandoffPayload(
            nickname: "bob",
            noiseStaticPrivateKey: noiseKey.rawRepresentation,
            ed25519SigningPrivateKey: signingKey.rawRepresentation,
            nostrPrivateKey: nostrKey,
            peers: [
                AppClipHandoffPeer(
                    noisePublicKey: peerNoise,
                    signingPublicKey: peerSigning,
                    nickname: "alice",
                    nostrNpub: nil,
                    isVerified: true
                )
            ],
            messages: [
                AppClipHandoffMessage(
                    id: "msg-1",
                    senderNickname: "alice",
                    senderPeerIDHex: String(peerNoise.sha256Fingerprint().prefix(16)),
                    recipientPeerIDHex: nil,
                    content: "welcome to the mesh",
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                    isFromSelf: false
                )
            ],
            lastActivePeerIDHex: nil
        )

        try store.stage(payload)
        let loaded = try #require(store.pending())
        #expect(loaded == payload)

        // Tampering with ciphertext causes validation failure and shreds envelope + key.
        var tampered = try #require(defaults.data(forKey: AppClipHandoffStore.storageKey))
        tampered[tampered.count - 1] ^= 0xFF
        defaults.set(tampered, forKey: AppClipHandoffStore.storageKey)
        #expect(store.pending() == nil)
        #expect(defaults.data(forKey: AppClipHandoffStore.storageKey) == nil)
        if case .notFound = keyStore.loadKeyWithResult() {
            // expected
        } else {
            Issue.record("Expected key to be deleted after tampering")
        }
    }

    @Test
    func importerTransfersIdentityOnFreshInstallAndPreservesExistingFullAppIdentity() throws {
        let suiteName = "bitchat.tests.appclip.import.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Simulate fresh 2.x launch order: legacy migration runs first and marks complete.
        PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults)
        #expect(PrivacyModeSettings.currentMode(in: defaults) == .everyday)

        let keyStore = InMemoryAppClipHandoffKeyStore(scope: suiteName)
        let store = AppClipHandoffStore(defaults: defaults, keyStore: keyStore)
        let keychain = PreviewKeychainManager()
        let idBridge = NostrIdentityBridge(keychain: keychain)

        let clipNoise = Curve25519.KeyAgreement.PrivateKey()
        let clipSigning = Curve25519.Signing.PrivateKey()
        let clipNostr = try BitSecp256k1.SchnorrPrivateKey().dataRepresentation

        let payload = AppClipHandoffPayload(
            nickname: "clip-bob",
            noiseStaticPrivateKey: clipNoise.rawRepresentation,
            ed25519SigningPrivateKey: clipSigning.rawRepresentation,
            nostrPrivateKey: clipNostr
        )
        try store.stage(payload)

        let imported = try #require(
            AppClipHandoffImporter.importIfFreshInstall(
                store: store,
                keychain: keychain,
                idBridge: idBridge,
                defaults: defaults
            )
        )
        #expect(imported.nickname == "clip-bob")
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == clipNoise.rawRepresentation)
        #expect(keychain.getIdentityKey(forKey: "ed25519SigningKey") == clipSigning.rawRepresentation)
        #expect((try? idBridge.getCurrentNostrIdentity()?.privateKey) == clipNostr)
        #expect(defaults.string(forKey: "bitchat.nickname") == "clip-bob")
        #expect(defaults.bool(forKey: OnboardingState.completedKey) == true)
        #expect(PrivacyModeSettings.currentMode(in: defaults) == .everyday)
        #expect(store.pending() == nil)

        // A subsequent App Clip handoff MUST NOT overwrite an existing full-app identity.
        let secondNoise = Curve25519.KeyAgreement.PrivateKey()
        let secondSigning = Curve25519.Signing.PrivateKey()
        try store.stage(
            AppClipHandoffPayload(
                nickname: "intruder",
                noiseStaticPrivateKey: secondNoise.rawRepresentation,
                ed25519SigningPrivateKey: secondSigning.rawRepresentation
            )
        )
        let ignored = AppClipHandoffImporter.importIfFreshInstall(
            store: store,
            keychain: keychain,
            idBridge: idBridge,
            defaults: defaults
        )
        #expect(ignored == nil)
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == clipNoise.rawRepresentation)
        #expect(store.pending() == nil)
    }

    @Test
    func keychainCleanupCoversClipAccessGroup() {
        var deletedGroups: [String] = []
        let ok = KeychainManager.deleteApplicationOwnedAccessGroups(
            appGroup: "group.chat.bitchat",
            pushAccessGroup: "L3N5LHJD5Y.chat.bitchat.push",
            shareAccessGroup: "L3N5LHJD5Y.chat.bitchat.share",
            clipAccessGroup: "L3N5LHJD5Y.chat.bitchat.Clip"
        ) { group in
            deletedGroups.append(group)
            return errSecSuccess
        }
        #expect(ok == true)
        #expect(deletedGroups.contains("L3N5LHJD5Y.chat.bitchat.Clip"))
    }

    @Test
    func reinstallSharedContentCleanupPreservesPendingAppClipHandoff() throws {
        let suiteName = "bitchat.tests.appclip.reinstall.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keyStore = InMemoryAppClipHandoffKeyStore(scope: suiteName)
        let store = AppClipHandoffStore(defaults: defaults, keyStore: keyStore)
        let noiseKey = Curve25519.KeyAgreement.PrivateKey()
        let signingKey = Curve25519.Signing.PrivateKey()
        let payload = AppClipHandoffPayload(
            nickname: "clip-reinstall",
            noiseStaticPrivateKey: noiseKey.rawRepresentation,
            ed25519SigningPrivateKey: signingKey.rawRepresentation
        )
        try store.stage(payload)

        #if os(iOS)
        KeychainManager.clearSharedContentForReinstall(in: defaults)
        #endif
        #expect(store.pending() == payload)
    }

    @Test
    func stageTrimmingMessagesHandlesOversizedContentAndEnvelopeBudget() throws {
        let suiteName = "bitchat.tests.appclip.budget.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keyStore = InMemoryAppClipHandoffKeyStore(scope: suiteName)
        let store = AppClipHandoffStore(defaults: defaults, keyStore: keyStore)
        let noiseKey = Curve25519.KeyAgreement.PrivateKey()
        let signingKey = Curve25519.Signing.PrivateKey()

        // 1. Oversized individual message (6,000+ UTF-8 bytes with multi-byte emoji) is cleanly bounded.
        let hugeContent = String(repeating: "a🔥", count: 1_500) // 7,500 UTF-8 bytes
        let boundedPayload = AppClipHandoffPayload(
            nickname: "clip-budget",
            noiseStaticPrivateKey: noiseKey.rawRepresentation,
            ed25519SigningPrivateKey: signingKey.rawRepresentation,
            messages: [
                AppClipHandoffMessage(
                    id: "huge-1",
                    senderNickname: "alice",
                    senderPeerIDHex: "0123456789abcdef",
                    recipientPeerIDHex: nil,
                    content: hugeContent,
                    timestamp: Date(),
                    isFromSelf: false
                )
            ]
        )
        #expect(boundedPayload.messages.count == 1)
        #expect(boundedPayload.messages[0].content.utf8.count <= AppClipHandoffPayload.maxMessageContentBytes)
        try store.stageTrimmingMessagesIfNeeded(boundedPayload)
        #expect(store.pending()?.messages.first?.id == "huge-1")

        // 2. 200 × ~3,000 B messages (~600 KiB > 192 KiB cap) evicts oldest messages while keeping identity & newest.
        let largeBody = String(repeating: "x", count: 3_000)
        let manyMessages = (0..<200).map { idx in
            AppClipHandoffMessage(
                id: "m-\(idx)",
                senderNickname: "alice",
                senderPeerIDHex: "0123456789abcdef",
                recipientPeerIDHex: nil,
                content: largeBody,
                timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx)),
                isFromSelf: false
            )
        }
        let oversizedHistory = AppClipHandoffPayload(
            nickname: "clip-budget",
            noiseStaticPrivateKey: noiseKey.rawRepresentation,
            ed25519SigningPrivateKey: signingKey.rawRepresentation,
            messages: manyMessages
        )
        try store.stageTrimmingMessagesIfNeeded(oversizedHistory)
        let restored = try #require(store.pending())
        #expect(restored.noiseStaticPrivateKey == noiseKey.rawRepresentation)
        #expect(restored.ed25519SigningPrivateKey == signingKey.rawRepresentation)
        #expect(!restored.messages.isEmpty)
        #expect(restored.messages.count < 200)
        #expect(restored.messages.last?.id == "m-199")
    }

    @Test
    func handoffMessagePreservesDeliveryStatusAndDecodesLegacyEnvelopes() throws {
        let delivered = AppClipHandoffMessage(
            id: "dm-1",
            senderNickname: "bob",
            senderPeerIDHex: "aaaaaaaaaaaaaaaa",
            recipientPeerIDHex: "bbbbbbbbbbbbbbbb",
            content: "hello privately",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isFromSelf: true,
            isDelivered: true
        )
        let encoded = try JSONEncoder().encode(delivered)
        let decoded = try JSONDecoder().decode(AppClipHandoffMessage.self, from: encoded)
        #expect(decoded.isDelivered == true)

        // Legacy payload JSON without `isDelivered` decodes cleanly as false.
        let legacyJSON = Data("""
        {
            "id": "dm-legacy",
            "senderNickname": "bob",
            "senderPeerIDHex": "aaaaaaaaaaaaaaaa",
            "recipientPeerIDHex": "bbbbbbbbbbbbbbbb",
            "content": "legacy",
            "timestamp": 1700000000,
            "isFromSelf": true
        }
        """.utf8)
        let legacyDecoded = try JSONDecoder().decode(AppClipHandoffMessage.self, from: legacyJSON)
        #expect(legacyDecoded.isDelivered == false)
    }

    @Test
    func pendingRetainsEnvelopeAndKeyWhenKeychainTemporarilyUnavailable() throws {
        final class ToggleableKeyStore: AppClipHandoffKeyStore {
            var key: SymmetricKey?
            var isLocked = false
            var deleteCallCount = 0

            func loadKeyWithResult() -> AppClipHandoffKeyReadResult {
                if isLocked { return .temporarilyUnavailable }
                guard let key else { return .notFound }
                return .found(key)
            }

            @discardableResult
            func saveKey(_ key: SymmetricKey) -> Bool {
                self.key = key
                return true
            }

            func deleteKey() {
                deleteCallCount += 1
                key = nil
            }
        }

        let suiteName = "bitchat.tests.appclip.locked.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keyStore = ToggleableKeyStore()
        let store = AppClipHandoffStore(defaults: defaults, keyStore: keyStore)
        let noiseKey = Curve25519.KeyAgreement.PrivateKey()
        let signingKey = Curve25519.Signing.PrivateKey()
        let payload = AppClipHandoffPayload(
            nickname: "clip-locked",
            noiseStaticPrivateKey: noiseKey.rawRepresentation,
            ed25519SigningPrivateKey: signingKey.rawRepresentation
        )
        try store.stage(payload)

        // While Keychain is transiently unavailable (e.g. before first unlock),
        // pending() must fail closed without discarding the envelope or key.
        keyStore.isLocked = true
        #expect(store.pending() == nil)
        #expect(defaults.data(forKey: AppClipHandoffStore.storageKey) != nil)
        #expect(keyStore.deleteCallCount == 0)

        // Once unlocked, the retained handoff opens cleanly.
        keyStore.isLocked = false
        #expect(store.pending() == payload)
    }
}
