import CryptoKit
import Foundation
import XCTest
import BitFoundation
@testable import bitchat

final class SecureIdentityStateManagerTests: XCTestCase {
    func test_upsertCryptographicIdentity_withoutClaimedNicknameDoesNotCreateSocialIdentity() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "aa", count: 32)
        let peerID = PeerID(str: String(fingerprint.prefix(16)))

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: 0x22, count: 32),
            claimedNickname: nil
        )

        let inserted = await waitUntil {
            manager.getCryptoIdentitiesByPeerIDPrefix(peerID).count == 1
        }
        XCTAssertTrue(inserted)
        XCTAssertNil(manager.getSocialIdentity(for: fingerprint))
    }

    func test_upsertCryptographicIdentity_updatesExistingKeyAndPreservesSigningKey() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "ab", count: 32)
        let peerID = PeerID(str: String(fingerprint.prefix(16)))
        let originalNoiseKey = Data(repeating: 0x11, count: 32)
        let updatedNoiseKey = Data(repeating: 0x33, count: 32)
        let signingKey = Data(repeating: 0x22, count: 32)

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: originalNoiseKey,
            signingPublicKey: signingKey,
            claimedNickname: nil
        )
        _ = await waitUntil {
            manager.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.publicKey == originalNoiseKey
        }

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: updatedNoiseKey,
            signingPublicKey: nil,
            claimedNickname: nil
        )

        let updated = await waitUntil {
            guard let identity = manager.getCryptoIdentitiesByPeerIDPrefix(peerID).first else { return false }
            return identity.publicKey == updatedNoiseKey && identity.signingPublicKey == signingKey
        }
        XCTAssertTrue(updated)
    }

    func test_upsertCryptographicIdentity_tracksByPeerIDPrefixAndClaimedNickname() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let noisePublicKey = Data(repeating: 0x11, count: 32)
        let signingPublicKey = Data(repeating: 0x22, count: 32)
        let fingerprint = noisePublicKey.sha256Fingerprint()

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: "Alice"
        )

        let socialIdentityLoaded = await waitUntil {
            manager.getSocialIdentity(for: fingerprint)?.claimedNickname == "Alice"
        }
        XCTAssertTrue(socialIdentityLoaded)
        let matches = manager.getCryptoIdentitiesByPeerIDPrefix(PeerID(publicKey: noisePublicKey))
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.fingerprint, fingerprint)
        XCTAssertEqual(matches.first?.publicKey, noisePublicKey)
        XCTAssertEqual(matches.first?.signingPublicKey, signingPublicKey)
    }

    func test_upsertCryptographicIdentity_refusesToReplacePinnedSigningKey() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let noisePublicKey = Data(repeating: 0x11, count: 32)
        let fingerprint = noisePublicKey.sha256Fingerprint()
        let peerID = PeerID(publicKey: noisePublicKey)
        let victimSigningKey = Data(repeating: 0x22, count: 32)
        let attackerSigningKey = Data(repeating: 0x66, count: 32)

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: victimSigningKey,
            claimedNickname: "victim"
        )
        let pinned = await waitUntil {
            manager.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey == victimSigningKey
        }
        XCTAssertTrue(pinned)

        // Attacker upsert with a different signing key must be refused in
        // full — signing key AND claimed nickname stay the victim's.
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: attackerSigningKey,
            claimedNickname: "attacker"
        )

        // Synchronous reads fence the manager's pending barrier writes.
        XCTAssertEqual(
            manager.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey,
            victimSigningKey
        )
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.claimedNickname, "victim")

        // The legitimate peer (same signing key) can still update.
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: victimSigningKey,
            claimedNickname: "victim-renamed"
        )
        let renamed = await waitUntil {
            manager.getSocialIdentity(for: fingerprint)?.claimedNickname == "victim-renamed"
        }
        XCTAssertTrue(renamed)
        XCTAssertEqual(
            manager.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey,
            victimSigningKey
        )
    }

    func test_recordInviteSigningKey_onlyANoiseSessionSettlesAConflictingAnnounce() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let noiseKey = Data(repeating: 0x11, count: 32)
        let fingerprint = noiseKey.sha256Fingerprint()
        let peerID = PeerID(publicKey: noiseKey)
        let inviteKey = Data(repeating: 0x22, count: 32)
        let announcedKey = Data(repeating: 0x33, count: 32)

        manager.recordInviteSigningKey(inviteKey, fingerprint: fingerprint, noisePublicKey: noiseKey, claimedNickname: "Bob")
        XCTAssertNil(manager.signingPublicKey(forFingerprint: fingerprint))
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.claimedNickname, "Bob")

        // A different announced key is not pinned either, also after a restart.
        let reloaded = SecureIdentityStateManager(keychain)
        reloaded.upsertCryptographicIdentity(
            fingerprint: fingerprint, noisePublicKey: noiseKey, signingPublicKey: announcedKey, claimedNickname: nil
        )
        XCTAssertNil(reloaded.signingPublicKey(forFingerprint: fingerprint))
        XCTAssertEqual(reloaded.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.crewSigningPublicKey, inviteKey)

        reloaded.applyAuthenticatedPeerState(
            fingerprint: fingerprint, noisePublicKey: noiseKey, signingPublicKey: announcedKey, markPrivateMediaCapable: false
        )
        XCTAssertEqual(reloaded.signingPublicKey(forFingerprint: fingerprint), announcedKey)
        XCTAssertEqual(reloaded.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.crewSigningPublicKey, announcedKey)
    }

    func test_recordInviteSigningKey_matchingAnnounceIsPinned() {
        let manager = SecureIdentityStateManager(MockKeychain())
        let noiseKey = Data(repeating: 0x11, count: 32)
        let fingerprint = noiseKey.sha256Fingerprint()
        let signingKey = Data(repeating: 0x22, count: 32)

        manager.recordInviteSigningKey(signingKey, fingerprint: fingerprint, noisePublicKey: noiseKey, claimedNickname: "Bob")
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint, noisePublicKey: noiseKey, signingPublicKey: signingKey, claimedNickname: "Bob"
        )
        XCTAssertEqual(manager.signingPublicKey(forFingerprint: fingerprint), signingKey)
    }

    func test_lockedLaunch_replayedInviteKeyDoesNotChangeAPinnedContact() {
        let keychain = LockableIdentityKeychain()
        let noiseKey = Data(repeating: 0x11, count: 32)
        let fingerprint = noiseKey.sha256Fingerprint()
        let pinnedKey = Data(repeating: 0x22, count: 32)
        let earlier = SecureIdentityStateManager(keychain)
        // Only a peer the user has a relationship with is saved.
        earlier.setVerified(fingerprint: fingerprint, verified: true)
        earlier.upsertCryptographicIdentity(
            fingerprint: fingerprint, noisePublicKey: noiseKey, signingPublicKey: pinnedKey, claimedNickname: "Bob"
        )
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        session.recordInviteSigningKey(
            Data(repeating: 0x33, count: 32), fingerprint: fingerprint, noisePublicKey: noiseKey, claimedNickname: "Mallory"
        )
        keychain.isLocked = false
        session.retryDeferredLoad()

        XCTAssertEqual(session.signingPublicKey(forFingerprint: fingerprint), pinnedKey)
        XCTAssertEqual(session.getSocialIdentity(for: fingerprint)?.claimedNickname, "Bob")
    }

    func test_cryptographicIdentity_persistsAcrossReinitAndKeepsSigningKeyPin() async {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let noisePublicKey = Data(repeating: 0x13, count: 32)
        let fingerprint = noisePublicKey.sha256Fingerprint()
        let peerID = PeerID(publicKey: noisePublicKey)
        let victimSigningKey = Data(repeating: 0x24, count: 32)
        let attackerSigningKey = Data(repeating: 0x77, count: 32)

        // Only a peer the user has a relationship with is saved.
        manager.setVerified(fingerprint: fingerprint, verified: true)
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: victimSigningKey,
            claimedNickname: "victim"
        )
        let pinned = await waitUntil {
            manager.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey == victimSigningKey
        }
        XCTAssertTrue(pinned)
        manager.forceSave()

        // Simulated app restart: the pin must survive and still refuse a
        // different signing key.
        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(
            reloaded.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey,
            victimSigningKey
        )

        reloaded.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: attackerSigningKey,
            claimedNickname: "attacker"
        )
        XCTAssertEqual(
            reloaded.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey,
            victimSigningKey
        )
        XCTAssertEqual(reloaded.getSocialIdentity(for: fingerprint)?.claimedNickname, "victim")
    }

    func test_setBlocked_clearsFavoriteState() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "ab", count: 32)

        manager.updateSocialIdentity(
            SocialIdentity(
                fingerprint: fingerprint,
                localPetname: nil,
                claimedNickname: "Unknown",
                trustLevel: .unknown,
                isFavorite: true,
                isBlocked: false,
                notes: nil
            )
        )
        manager.setBlocked(fingerprint, isBlocked: true)
        let blockedSet = await waitUntil { manager.isBlocked(fingerprint: fingerprint) }
        XCTAssertTrue(blockedSet)

        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.isFavorite, false)
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.claimedNickname, "Unknown")
    }

    func test_isBlocked_unknownFingerprintReturnsFalse() {
        let manager = SecureIdentityStateManager(MockKeychain())

        XCTAssertFalse(manager.isBlocked(fingerprint: String(repeating: "ff", count: 32)))
    }

    func test_setVerified_updatesTrustLevelAndVerifiedSet() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "cd", count: 32)

        manager.updateSocialIdentity(
            SocialIdentity(
                fingerprint: fingerprint,
                localPetname: nil,
                claimedNickname: "Peer",
                trustLevel: .unknown,
                isFavorite: false,
                isBlocked: false,
                notes: nil
            )
        )
        manager.setVerified(fingerprint: fingerprint, verified: true)

        let verifiedSet = await waitUntil { manager.isVerified(fingerprint: fingerprint) }
        XCTAssertTrue(verifiedSet)
        XCTAssertTrue(manager.getVerifiedFingerprints().contains(fingerprint))
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.trustLevel, .verified)
    }

    func test_forceSave_persistsSocialIdentityAcrossReinit() async {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let fingerprint = String(repeating: "ef", count: 32)

        manager.updateSocialIdentity(
            SocialIdentity(
                fingerprint: fingerprint,
                localPetname: "Friend",
                claimedNickname: "Bob",
                trustLevel: .trusted,
                isFavorite: true,
                isBlocked: false,
                notes: "updated"
            )
        )
        manager.forceSave()

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(reloaded.getSocialIdentity(for: fingerprint)?.claimedNickname, "Bob")
        XCTAssertEqual(reloaded.getSocialIdentity(for: fingerprint)?.localPetname, "Friend")
    }

    func test_upsertCryptographicIdentity_sameClaimedNicknamePreservesExistingSocialIdentity() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "35", count: 32)

        manager.updateSocialIdentity(
            SocialIdentity(
                fingerprint: fingerprint,
                localPetname: "Pal",
                claimedNickname: "Alice",
                trustLevel: .trusted,
                isFavorite: true,
                isBlocked: false,
                notes: "keep me"
            )
        )
        _ = await waitUntil { manager.getSocialIdentity(for: fingerprint) != nil }

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: 0x22, count: 32),
            claimedNickname: "Alice"
        )

        let inserted = await waitUntil {
            manager.getCryptoIdentitiesByPeerIDPrefix(PeerID(str: String(fingerprint.prefix(16)))).count == 1
        }
        XCTAssertTrue(inserted)
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.localPetname, "Pal")
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.notes, "keep me")
        XCTAssertTrue(manager.getSocialIdentity(for: fingerprint)?.isFavorite == true)
    }

    func test_setBlocked_createsIdentityAndCanLaterUnblock() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "78", count: 32)

        manager.setBlocked(fingerprint, isBlocked: true)
        let blocked = await waitUntil {
            manager.isBlocked(fingerprint: fingerprint)
        }
        XCTAssertTrue(blocked)
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.claimedNickname, "Unknown")

        manager.setBlocked(fingerprint, isBlocked: false)
        let unblocked = await waitUntil {
            !manager.isBlocked(fingerprint: fingerprint)
        }
        XCTAssertTrue(unblocked)
    }

    func test_setVerified_false_downgradesTrustLevelToCasual() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "89", count: 32)

        manager.updateSocialIdentity(
            SocialIdentity(
                fingerprint: fingerprint,
                localPetname: nil,
                claimedNickname: "Verifier",
                trustLevel: .trusted,
                isFavorite: false,
                isBlocked: false,
                notes: nil
            )
        )
        _ = await waitUntil { manager.getSocialIdentity(for: fingerprint) != nil }

        manager.setVerified(fingerprint: fingerprint, verified: true)
        _ = await waitUntil { manager.isVerified(fingerprint: fingerprint) }

        manager.setVerified(fingerprint: fingerprint, verified: false)
        let downgraded = await waitUntil {
            !manager.isVerified(fingerprint: fingerprint) &&
            manager.getSocialIdentity(for: fingerprint)?.trustLevel == .casual
        }
        XCTAssertTrue(downgraded)
    }

    func test_setNostrBlocked_normalizesToLowercaseAndPersists() async {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let pubkey = "ABCDEF1234"

        manager.setNostrBlocked(pubkey, isBlocked: true)
        let nostrBlocked = await waitUntil {
            manager.isNostrBlocked(pubkeyHexLowercased: pubkey.lowercased())
        }
        XCTAssertTrue(nostrBlocked)
        manager.forceSave()

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(reloaded.getBlockedNostrPubkeys(), Set([pubkey.lowercased()]))
        XCTAssertTrue(reloaded.isNostrBlocked(pubkeyHexLowercased: pubkey))
    }

    func test_setNostrBlocked_falseRemovesExistingKey() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let pubkey = "ABCDEF1234"

        manager.setNostrBlocked(pubkey, isBlocked: true)
        _ = await waitUntil { manager.isNostrBlocked(pubkeyHexLowercased: pubkey) }

        manager.setNostrBlocked(pubkey, isBlocked: false)
        let cleared = await waitUntil {
            !manager.isNostrBlocked(pubkeyHexLowercased: pubkey) &&
            manager.getBlockedNostrPubkeys().isEmpty
        }
        XCTAssertTrue(cleared)
    }

    func test_corruptPersistedCache_fallsBackToEmptyState() {
        let keychain = MockKeychain()
        _ = keychain.saveIdentityKey(Data(repeating: 0x01, count: 32), forKey: "identityCacheEncryptionKey")
        _ = keychain.saveIdentityKey(Data([0xFF, 0x00, 0xAA]), forKey: "bitchat.identityCache.v2")

        let manager = SecureIdentityStateManager(keychain)

        XCTAssertTrue(manager.getVerifiedFingerprints().isEmpty)
        XCTAssertTrue(manager.getBlockedNostrPubkeys().isEmpty)
        XCTAssertNil(keychain.getIdentityKey(forKey: "bitchat.identityCache.v2"))
    }

    func test_clearAllIdentityData_removesCachedState() async {
        let manager = SecureIdentityStateManager(MockKeychain())
        let fingerprint = String(repeating: "12", count: 32)

        manager.setVerified(fingerprint: fingerprint, verified: true)
        manager.setNostrBlocked("ABCD", isBlocked: true)
        let primed = await waitUntil {
            manager.isVerified(fingerprint: fingerprint)
        }
        XCTAssertTrue(primed)

        manager.clearAllIdentityData()
        let cleared = await waitUntil {
            !manager.isVerified(fingerprint: fingerprint) &&
            manager.getBlockedNostrPubkeys().isEmpty
        }
        XCTAssertTrue(cleared)
    }

    func test_privateMediaCapabilityPinPersistsMonotonicallyAndPanicClearRemovesIt() async {
        let keychain = MockKeychain()
        let fingerprint = Data(repeating: 0x42, count: 32).sha256Fingerprint()
        let manager = SecureIdentityStateManager(keychain)
        // Only a peer the user has a relationship with is saved.
        manager.setVerified(fingerprint: fingerprint, verified: true)

        XCTAssertFalse(manager.hasObservedPrivateMediaCapability(fingerprint: fingerprint))
        manager.markPrivateMediaCapable(fingerprint: fingerprint)
        XCTAssertTrue(
            manager.hasObservedPrivateMediaCapability(fingerprint: fingerprint),
            "pin insertion must be synchronously visible to the next downgrade decision"
        )

        // Re-marking is idempotent, and the encrypted cache carries the pin
        // across launches.
        manager.markPrivateMediaCapable(fingerprint: fingerprint)
        manager.forceSave()
        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertTrue(reloaded.hasObservedPrivateMediaCapability(fingerprint: fingerprint))

        // ChatViewModel's panic path calls this same wipe after deleting
        // keychain data; the in-memory pin must disappear immediately too.
        reloaded.clearAllIdentityData()
        let cleared = await waitUntil {
            !reloaded.hasObservedPrivateMediaCapability(fingerprint: fingerprint)
        }
        XCTAssertTrue(cleared)
    }

    func test_noiseAuthenticatedSigningKeyBindingPersistsAndPanicClearRemovesIt() async {
        let keychain = MockKeychain()
        let fingerprint = Data(repeating: 0x31, count: 32).sha256Fingerprint()
        let firstKey = Data(repeating: 0x41, count: 32)
        let rotatedKey = Data(repeating: 0x42, count: 32)
        let manager = SecureIdentityStateManager(keychain)
        // Only a peer the user has a relationship with is saved.
        manager.setVerified(fingerprint: fingerprint, verified: true)

        manager.bindAuthenticatedSigningPublicKey(firstKey, fingerprint: fingerprint)
        XCTAssertEqual(manager.authenticatedSigningPublicKey(forFingerprint: fingerprint), firstKey)
        // A later authenticated Noise session may legitimately rotate the
        // announcement signing key.
        manager.bindAuthenticatedSigningPublicKey(rotatedKey, fingerprint: fingerprint)
        XCTAssertEqual(manager.authenticatedSigningPublicKey(forFingerprint: fingerprint), rotatedKey)

        manager.forceSave()
        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(reloaded.authenticatedSigningPublicKey(forFingerprint: fingerprint), rotatedKey)

        reloaded.clearAllIdentityData()
        let cleared = await waitUntil {
            reloaded.authenticatedSigningPublicKey(forFingerprint: fingerprint) == nil
        }
        XCTAssertTrue(cleared)
    }

    func test_forceSave_withFailingCacheWriteDoesNotPersistCache() async {
        let keychain = FailingCacheSaveKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let fingerprint = String(repeating: "de", count: 32)

        manager.setVerified(fingerprint: fingerprint, verified: true)
        let primed = await waitUntil { manager.isVerified(fingerprint: fingerprint) }
        XCTAssertTrue(primed)

        manager.forceSave()

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertFalse(reloaded.isVerified(fingerprint: fingerprint))
    }

    func test_upsertCryptographicIdentity_skipsRedundantKeychainWritesWhenUnchanged() async {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: false)
        let manager = SecureIdentityStateManager(keychain)
        let noisePublicKey = Data(repeating: 0x42, count: 32)
        let signingPublicKey = Data(repeating: 0x43, count: 32)
        let fingerprint = noisePublicKey.sha256Fingerprint()
        // Only a peer the user has a relationship with is saved.
        manager.setVerified(fingerprint: fingerprint, verified: true)
        XCTAssertEqual(keychain.cacheSaveCount, 1)

        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: "Alice"
        )
        let savedInitial = await waitUntil { keychain.cacheSaveCount == 2 }
        XCTAssertTrue(savedInitial)

        // Repeated identical periodic announces must not re-encrypt and flush the Keychain cache.
        for _ in 0..<5 {
            manager.upsertCryptographicIdentity(
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                claimedNickname: "Alice"
            )
        }
        // Fence barrier writes with a synchronous read.
        XCTAssertEqual(manager.getSocialIdentity(for: fingerprint)?.claimedNickname, "Alice")
        XCTAssertEqual(keychain.cacheSaveCount, 2)

        // A real mutation (nickname update) still persists.
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: "Alice2"
        )
        let savedUpdate = await waitUntil { keychain.cacheSaveCount == 3 }
        XCTAssertTrue(savedUpdate)
    }

    func test_upsertCryptographicIdentity_retriesFailedKeychainWriteOnIdenticalAnnounce() async {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: false)
        let manager = SecureIdentityStateManager(keychain)
        let noisePublicKey = Data(repeating: 0x52, count: 32)
        let signingPublicKey = Data(repeating: 0x53, count: 32)
        let fingerprint = noisePublicKey.sha256Fingerprint()
        let peerID = PeerID(publicKey: noisePublicKey)
        // Only a peer the user has a relationship with is saved.
        manager.setVerified(fingerprint: fingerprint, verified: true)
        XCTAssertEqual(keychain.cacheSaveCount, 1)

        // First write fails transiently.
        keychain.setShouldFailCacheSave(true)
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: "Bob"
        )
        let attemptedInitial = await waitUntil { keychain.cacheSaveCount == 2 }
        XCTAssertTrue(attemptedInitial)

        // Keychain recovers; an identical periodic announce must retry and persist.
        keychain.setShouldFailCacheSave(false)
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: "Bob"
        )
        let retried = await waitUntil { keychain.cacheSaveCount == 3 }
        XCTAssertTrue(retried)

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(
            reloaded.getCryptoIdentitiesByPeerIDPrefix(peerID).first?.signingPublicKey,
            signingPublicKey
        )
        XCTAssertEqual(reloaded.getSocialIdentity(for: fingerprint)?.claimedNickname, "Bob")
    }

    func test_updateSocialIdentity_retriesFailedKeychainWriteOnIdenticalUpdate() {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: true)
        let manager = SecureIdentityStateManager(keychain)
        let fingerprint = String(repeating: "a1", count: 32)
        let identity = SocialIdentity(
            fingerprint: fingerprint,
            localPetname: "Dan",
            claimedNickname: "dan",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        )

        manager.updateSocialIdentity(identity)
        XCTAssertEqual(keychain.cacheSaveCount, 1)

        keychain.setShouldFailCacheSave(false)
        manager.updateSocialIdentity(identity)
        XCTAssertEqual(keychain.cacheSaveCount, 2)

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(reloaded.getSocialIdentity(for: fingerprint)?.localPetname, "Dan")
    }

    func test_setVerified_retriesFailedKeychainWriteOnRepeatedVerify() {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: true)
        let manager = SecureIdentityStateManager(keychain)
        let fingerprint = String(repeating: "b2", count: 32)

        manager.setVerified(fingerprint: fingerprint, verified: true)
        XCTAssertEqual(keychain.cacheSaveCount, 1)

        keychain.setShouldFailCacheSave(false)
        manager.setVerified(fingerprint: fingerprint, verified: true)
        XCTAssertEqual(keychain.cacheSaveCount, 2)

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertTrue(reloaded.isVerified(fingerprint: fingerprint))
    }

    func test_recordVouch_retriesFailedKeychainWriteOnRepeatedVouch() {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: true)
        let manager = SecureIdentityStateManager(keychain)
        let voucher = String(repeating: "c3", count: 32)
        let vouchee = String(repeating: "d4", count: 32)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        manager.setVerified(fingerprint: voucher, verified: true)
        XCTAssertTrue(manager.recordVouch(voucheeFingerprint: vouchee, voucherFingerprint: voucher, timestamp: now, now: now))
        XCTAssertEqual(keychain.cacheSaveCount, 2)

        keychain.setShouldFailCacheSave(false)
        XCTAssertTrue(manager.recordVouch(voucheeFingerprint: vouchee, voucherFingerprint: voucher, timestamp: now, now: now))
        XCTAssertEqual(keychain.cacheSaveCount, 3)

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(reloaded.validVouchers(for: vouchee, now: now).map(\.voucherFingerprint), [voucher])
    }

    func test_markVouchBatchSent_retriesFailedKeychainWriteOnSameDate() {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: true)
        let manager = SecureIdentityStateManager(keychain)
        let fingerprint = String(repeating: "e5", count: 32)
        let sentAt = Date(timeIntervalSince1970: 1_700_000_000)

        manager.markVouchBatchSent(to: fingerprint, at: sentAt)
        XCTAssertEqual(keychain.cacheSaveCount, 1)

        keychain.setShouldFailCacheSave(false)
        manager.markVouchBatchSent(to: fingerprint, at: sentAt)
        XCTAssertEqual(keychain.cacheSaveCount, 2)

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertEqual(reloaded.lastVouchBatchSent(to: fingerprint), sentAt)
    }

    func test_clearAllIdentityData_clearsPendingSaveAfterFailedWrite() async {
        let keychain = FailingCacheSaveKeychain(shouldFailCacheSave: true)
        let manager = SecureIdentityStateManager(keychain)
        let noisePublicKey = Data(repeating: 0x62, count: 32)
        let signingPublicKey = Data(repeating: 0x63, count: 32)
        let fingerprint = noisePublicKey.sha256Fingerprint()

        // Only a peer the user has a relationship with is saved.
        manager.setVerified(fingerprint: fingerprint, verified: true)
        manager.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: "Carol"
        )
        let attemptedInitial = await waitUntil { keychain.cacheSaveCount == 2 }
        XCTAssertTrue(attemptedInitial)

        // Panic wipe while a failed save is still pending must not let a later
        // flush recreate the cache item in Keychain.
        manager.clearAllIdentityData()
        keychain.setShouldFailCacheSave(false)
        manager.forceSave()

        XCTAssertEqual(keychain.cacheSaveCount, 2)
        XCTAssertNil(keychain.getIdentityKey(forKey: "bitchat.identityCache.v2"))
    }

    func test_identityCache_decodesLegacyPayloadContainingNicknameIndexAndLastInteractions() throws {
        let fingerprint = String(repeating: "ab", count: 32)
        let legacyJSON = """
        {
            "socialIdentities": {
                "\(fingerprint)": {
                    "fingerprint": "\(fingerprint)",
                    "localPetname": "Buddy",
                    "claimedNickname": "Alice",
                    "trustLevel": "trusted",
                    "isFavorite": true,
                    "isBlocked": false,
                    "notes": null
                }
            },
            "nicknameIndex": {
                "Alice": ["\(fingerprint)"]
            },
            "verifiedFingerprints": ["\(fingerprint)"],
            "lastInteractions": {
                "\(fingerprint)": 1700000000
            },
            "cryptographicIdentities": {}
        }
        """

        let decoded = try JSONDecoder().decode(IdentityCache.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.socialIdentities[fingerprint]?.claimedNickname, "Alice")
        XCTAssertEqual(decoded.socialIdentities[fingerprint]?.localPetname, "Buddy")
        XCTAssertTrue(decoded.verifiedFingerprints.contains(fingerprint))
    }

    func test_associatedNostrBlock_persistsAcrossReloadAndClearsOnUnblock() {
        let keychain = MockKeychain()
        let fingerprint = String(repeating: "ef", count: 32)
        let nostrHex = String(repeating: "ab", count: 32)

        let manager = SecureIdentityStateManager(keychain)
        manager.setBlocked(fingerprint, isBlocked: true)
        manager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrHex)
        manager.forceSave()

        XCTAssertTrue(manager.isBlocked(fingerprint: fingerprint))
        XCTAssertTrue(manager.isNostrBlocked(pubkeyHexLowercased: nostrHex))

        // Simulate app relaunch: the fingerprint -> Nostr block link must survive
        // even though FavoritesPersistenceService no longer has the relationship.
        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertTrue(reloaded.isBlocked(fingerprint: fingerprint))
        XCTAssertTrue(reloaded.isNostrBlocked(pubkeyHexLowercased: nostrHex))

        reloaded.setBlocked(fingerprint, isBlocked: false)
        XCTAssertFalse(reloaded.isBlocked(fingerprint: fingerprint))
        XCTAssertFalse(reloaded.isNostrBlocked(pubkeyHexLowercased: nostrHex))
    }

    func test_associatedNostrBlock_preservesMultipleKeysAcrossReloadAndClearsAllOnUnblock() {
        let keychain = MockKeychain()
        let fingerprint = String(repeating: "ef", count: 32)
        let firstHex = String(repeating: "11", count: 32)
        let secondHex = String(repeating: "22", count: 32)

        let manager = SecureIdentityStateManager(keychain)
        manager.setBlocked(fingerprint, isBlocked: true)
        manager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: firstHex)
        manager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: secondHex)
        manager.forceSave()

        XCTAssertTrue(manager.isNostrBlocked(pubkeyHexLowercased: firstHex))
        XCTAssertTrue(manager.isNostrBlocked(pubkeyHexLowercased: secondHex))

        let reloaded = SecureIdentityStateManager(keychain)
        XCTAssertTrue(reloaded.isBlocked(fingerprint: fingerprint))
        XCTAssertTrue(reloaded.isNostrBlocked(pubkeyHexLowercased: firstHex))
        XCTAssertTrue(reloaded.isNostrBlocked(pubkeyHexLowercased: secondHex))

        reloaded.setBlocked(fingerprint, isBlocked: false)
        XCTAssertFalse(reloaded.isBlocked(fingerprint: fingerprint))
        XCTAssertFalse(reloaded.isNostrBlocked(pubkeyHexLowercased: firstHex))
        XCTAssertFalse(reloaded.isNostrBlocked(pubkeyHexLowercased: secondHex))

        let afterUnblock = SecureIdentityStateManager(keychain)
        XCTAssertFalse(afterUnblock.isBlocked(fingerprint: fingerprint))
        XCTAssertFalse(afterUnblock.isNostrBlocked(pubkeyHexLowercased: firstHex))
        XCTAssertFalse(afterUnblock.isNostrBlocked(pubkeyHexLowercased: secondHex))
    }

    /// A launch before first unlock cannot read the cache, so every save is
    /// skipped. On unlock the session's changes are replayed onto the
    /// persisted cache, changing only the fields the session changed.
    func test_lockedLaunch_replaysSessionChangesOntoPersistedCacheAfterUnlock() {
        let keychain = LockableIdentityKeychain()
        let earlierBlock = String(repeating: "a1", count: 32)
        let petnamed = String(repeating: "a2", count: 32)
        let sessionBlock = String(repeating: "a3", count: 32)
        let nostrHex = String(repeating: "b4", count: 32)

        let earlier = SecureIdentityStateManager(keychain)
        earlier.setBlocked(earlierBlock, isBlocked: true)
        earlier.updateSocialIdentity(SocialIdentity(
            fingerprint: petnamed,
            localPetname: "Mom",
            claimedNickname: "pat",
            trustLevel: .casual,
            isFavorite: false,
            isBlocked: false,
            notes: "call on sundays"
        ))
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        XCTAssertFalse(session.isBlocked(fingerprint: earlierBlock))
        session.setBlocked(sessionBlock, isBlocked: true)
        session.setAssociatedNostrBlock(forFingerprint: sessionBlock, nostrPubkeyHex: nostrHex)
        // Built from the empty session view, as a block of an unseen peer is.
        session.updateSocialIdentity(SocialIdentity(
            fingerprint: petnamed,
            localPetname: nil,
            claimedNickname: "pat-new",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: true,
            notes: nil
        ))

        session.retryDeferredLoad()
        XCTAssertFalse(session.isBlocked(fingerprint: earlierBlock), "still locked: nothing to recover yet")

        let recovered = expectation(
            forNotification: SecureIdentityStateManager.blockedUsersDidChangeNotification,
            object: nil
        )
        keychain.isLocked = false
        session.retryDeferredLoad()
        wait(for: [recovered], timeout: TestConstants.settleTimeout)

        XCTAssertTrue(session.isBlocked(fingerprint: earlierBlock))
        XCTAssertTrue(session.isBlocked(fingerprint: sessionBlock))
        XCTAssertTrue(session.isNostrBlocked(pubkeyHexLowercased: nostrHex))
        let merged = session.getSocialIdentity(for: petnamed)
        XCTAssertEqual(merged?.localPetname, "Mom")
        XCTAssertEqual(merged?.notes, "call on sundays")
        XCTAssertEqual(merged?.trustLevel, .casual)
        XCTAssertEqual(merged?.claimedNickname, "pat-new")
        XCTAssertEqual(merged?.isBlocked, true)

        let nextLaunch = SecureIdentityStateManager(keychain)
        XCTAssertTrue(nextLaunch.isBlocked(fingerprint: earlierBlock))
        XCTAssertTrue(nextLaunch.isBlocked(fingerprint: sessionBlock))
        XCTAssertTrue(nextLaunch.isNostrBlocked(pubkeyHexLowercased: nostrHex))
        XCTAssertEqual(nextLaunch.getSocialIdentity(for: petnamed)?.localPetname, "Mom")
        nextLaunch.setBlocked(sessionBlock, isBlocked: false)
        XCTAssertFalse(nextLaunch.isNostrBlocked(pubkeyHexLowercased: nostrHex))
    }

    func test_lockedLaunch_replayStillRefusesSigningKeyThatConflictsWithPersistedPin() {
        let keychain = LockableIdentityKeychain()
        let fingerprint = String(repeating: "c5", count: 32)
        let shortID = PeerID(str: String(fingerprint.prefix(16)))
        let noiseKey = Data(repeating: 0x11, count: 32)
        let pinnedKey = Data(repeating: 0x22, count: 32)
        let forgedKey = Data(repeating: 0x33, count: 32)

        let earlier = SecureIdentityStateManager(keychain)
        // Only a peer the user has a relationship with is saved.
        earlier.setVerified(fingerprint: fingerprint, verified: true)
        earlier.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: pinnedKey,
            claimedNickname: nil
        )
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        // The session cannot see the pin, so it accepts this key for now.
        session.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: forgedKey,
            claimedNickname: nil
        )

        keychain.isLocked = false
        session.retryDeferredLoad()

        XCTAssertEqual(session.getCryptoIdentitiesByPeerIDPrefix(shortID).first?.signingPublicKey, pinnedKey)
        let nextLaunch = SecureIdentityStateManager(keychain)
        XCTAssertEqual(nextLaunch.getCryptoIdentitiesByPeerIDPrefix(shortID).first?.signingPublicKey, pinnedKey)
    }

    /// A panic wipe while the keychain is locked can delete nothing; recovery
    /// must not bring the old cache back.
    func test_panicWipeWhileLocked_recoveryStartsFromEmptyCache() {
        let keychain = LockableIdentityKeychain()
        let earlierBlock = String(repeating: "d6", count: 32)
        let afterWipe = String(repeating: "d7", count: 32)

        let earlier = SecureIdentityStateManager(keychain)
        earlier.setBlocked(earlierBlock, isBlocked: true)
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        session.clearAllIdentityData()
        session.setBlocked(afterWipe, isBlocked: true)

        keychain.isLocked = false
        session.retryDeferredLoad()

        XCTAssertFalse(session.isBlocked(fingerprint: earlierBlock))
        XCTAssertTrue(session.isBlocked(fingerprint: afterWipe))
        let nextLaunch = SecureIdentityStateManager(keychain)
        XCTAssertFalse(nextLaunch.isBlocked(fingerprint: earlierBlock))
        XCTAssertTrue(nextLaunch.isBlocked(fingerprint: afterWipe))
    }

    func test_lockedLaunch_explicitUnblocksAndUnverifiesAreRecordedAcrossNoOpGuards() {
        let keychain = LockableIdentityKeychain()
        let noiseKey = Data(repeating: 0x41, count: 32)
        let noiseFingerprint = noiseKey.sha256Fingerprint()
        let standaloneNostrHex = String(repeating: "e1", count: 32)
        let linkedNostrHex = String(repeating: "e2", count: 32)
        let verifiedFingerprint = String(repeating: "e3", count: 32)

        let earlier = SecureIdentityStateManager(keychain)
        earlier.setNostrBlocked(standaloneNostrHex, isBlocked: true)
        earlier.setBlocked(noiseFingerprint, isBlocked: true)
        earlier.setAssociatedNostrBlock(forFingerprint: noiseFingerprint, nostrPubkeyHex: linkedNostrHex)
        earlier.setVerified(fingerprint: verifiedFingerprint, verified: true)
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        // Simulate an announce creating an unblocked session SocialIdentity before unblock.
        session.upsertCryptographicIdentity(
            fingerprint: noiseFingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: nil,
            claimedNickname: "alice"
        )
        session.setNostrBlocked(standaloneNostrHex, isBlocked: false)
        session.setBlocked(noiseFingerprint, isBlocked: false)
        session.setVerified(fingerprint: verifiedFingerprint, verified: false)

        keychain.isLocked = false
        session.retryDeferredLoad()

        XCTAssertFalse(session.isNostrBlocked(pubkeyHexLowercased: standaloneNostrHex))
        XCTAssertFalse(session.isBlocked(fingerprint: noiseFingerprint))
        XCTAssertFalse(session.isNostrBlocked(pubkeyHexLowercased: linkedNostrHex))
        XCTAssertFalse(session.isVerified(fingerprint: verifiedFingerprint))

        let nextLaunch = SecureIdentityStateManager(keychain)
        XCTAssertFalse(nextLaunch.isNostrBlocked(pubkeyHexLowercased: standaloneNostrHex))
        XCTAssertFalse(nextLaunch.isBlocked(fingerprint: noiseFingerprint))
        XCTAssertFalse(nextLaunch.isNostrBlocked(pubkeyHexLowercased: linkedNostrHex))
        XCTAssertFalse(nextLaunch.isVerified(fingerprint: verifiedFingerprint))
    }

    @MainActor
    func test_lockedLaunch_recoveryRefreshesVerifiedReplicaEncryptionStatusAndVouchAcceptance() async throws {
        let keychain = LockableIdentityKeychain()
        let peerNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let peerSigningPrivate = Curve25519.Signing.PrivateKey()
        let peerSigningKey = peerSigningPrivate.publicKey.rawRepresentation
        let peerFingerprint = peerNoiseKey.sha256Fingerprint()
        let peerShortID = PeerID(publicKey: peerNoiseKey)

        let voucheeNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let voucheeSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let voucheeFingerprint = voucheeNoiseKey.sha256Fingerprint()

        let earlier = SecureIdentityStateManager(keychain)
        earlier.applyAuthenticatedPeerState(
            fingerprint: peerFingerprint,
            noisePublicKey: peerNoiseKey,
            signingPublicKey: peerSigningKey,
            markPrivateMediaCapable: true
        )
        earlier.setVerified(fingerprint: peerFingerprint, verified: true)
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        let transport = MockTransport()
        transport.connectedPeers.insert(peerShortID)
        transport.peerFingerprints[peerShortID] = peerFingerprint
        transport.peerNoiseStates[peerShortID] = .established

        let locSuite = "locked-recovery-loc-\(UUID().uuidString)"
        let locDefaults = try XCTUnwrap(UserDefaults(suiteName: locSuite))
        defer { locDefaults.removePersistentDomain(forName: locSuite) }
        let vmSuite = "locked-recovery-vm-\(UUID().uuidString)"
        let vmDefaults = try XCTUnwrap(UserDefaults(suiteName: vmSuite))
        defer { vmDefaults.removePersistentDomain(forName: vmSuite) }

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: session,
            transport: transport,
            locationManager: LocationChannelManager(storage: locDefaults),
            userDefaults: vmDefaults,
            panicMediaWipe: {}
        )
        viewModel.updateEncryptionStatus(for: peerShortID)

        // While locked, the verified replica is empty and the live session looks unverified.
        XCTAssertFalse(viewModel.isVerifiedFingerprint(peerFingerprint))
        XCTAssertEqual(viewModel.getEncryptionStatus(for: peerShortID), .noiseSecured)

        let voucheeFpData = try XCTUnwrap(Data(hexString: voucheeFingerprint))
        let attestation = try XCTUnwrap(VouchAttestation.build(
            voucheeFingerprint: voucheeFpData,
            voucheeSigningKey: voucheeSigningKey,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            sign: { try? peerSigningPrivate.signature(for: $0) }
        ))
        let vouchPayload = try XCTUnwrap(VouchAttestation.encodeList([attestation]))
        viewModel.vouchCoordinator.handleVouchPayload(from: peerShortID, payload: vouchPayload)
        XCTAssertFalse(session.isVouched(fingerprint: voucheeFingerprint))

        keychain.isLocked = false
        session.retryDeferredLoad()

        let deadline = Date().addingTimeInterval(TestConstants.settleTimeout)
        while Date() < deadline {
            if viewModel.isVerifiedFingerprint(peerFingerprint)
                && viewModel.getEncryptionStatus(for: peerShortID) == .noiseVerified {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(viewModel.isVerifiedFingerprint(peerFingerprint))
        XCTAssertEqual(viewModel.getEncryptionStatus(for: peerShortID), .noiseVerified)
        XCTAssertEqual(viewModel.peerIdentityStore.encryptionStatuses[peerShortID], .noiseVerified)

        viewModel.vouchCoordinator.handleVouchPayload(from: peerShortID, payload: vouchPayload)
        XCTAssertTrue(session.isVouched(fingerprint: voucheeFingerprint))
    }

    /// A locked session cannot see persisted bindings or verifications, so it
    /// accepts vouched signing keys that the live vouch path refuses. Replay
    /// must refuse them again: a vouch never replaces a bound key and never
    /// binds a key for a peer I verified.
    @MainActor
    func test_lockedLaunch_replayedVouchKeepsPersistedSigningKeyBindings() async throws {
        let keychain = LockableIdentityKeychain()
        let newNoiseKey = { Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation }
        let newSigningKey = { Curve25519.Signing.PrivateKey().publicKey.rawRepresentation }

        let voucherNoiseKey = newNoiseKey()
        let voucherSigningPrivate = Curve25519.Signing.PrivateKey()
        let voucherFingerprint = voucherNoiseKey.sha256Fingerprint()
        let voucherShortID = PeerID(publicKey: voucherNoiseKey)

        // Verified contact with a Noise-authenticated binding.
        let verifiedNoiseKey = newNoiseKey()
        let verifiedFingerprint = verifiedNoiseKey.sha256Fingerprint()
        let verifiedKey = newSigningKey()
        // Unverified contact (the user gave it a name) with a Noise-authenticated binding.
        let boundNoiseKey = newNoiseKey()
        let boundFingerprint = boundNoiseKey.sha256Fingerprint()
        let boundKey = newSigningKey()
        // Verified contact without a binding (a cache from before bindings).
        let verifiedUnboundFingerprint = newNoiseKey().sha256Fingerprint()
        // Unknown peer: the live vouch path binds the vouched key.
        let unknownFingerprint = newNoiseKey().sha256Fingerprint()

        let earlier = SecureIdentityStateManager(keychain)
        earlier.applyAuthenticatedPeerState(
            fingerprint: verifiedFingerprint,
            noisePublicKey: verifiedNoiseKey,
            signingPublicKey: verifiedKey,
            markPrivateMediaCapable: false
        )
        earlier.setVerified(fingerprint: verifiedFingerprint, verified: true)
        earlier.updateSocialIdentity(SocialIdentity(
            fingerprint: boundFingerprint,
            localPetname: "Bo",
            claimedNickname: "bo",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        ))
        earlier.applyAuthenticatedPeerState(
            fingerprint: boundFingerprint,
            noisePublicKey: boundNoiseKey,
            signingPublicKey: boundKey,
            markPrivateMediaCapable: false
        )
        earlier.setVerified(fingerprint: verifiedUnboundFingerprint, verified: true)
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        let transport = MockTransport()
        transport.connectedPeers.insert(voucherShortID)
        transport.peerFingerprints[voucherShortID] = voucherFingerprint
        transport.peerNoiseStates[voucherShortID] = .established

        let locSuite = "locked-vouch-replay-loc-\(UUID().uuidString)"
        let locDefaults = try XCTUnwrap(UserDefaults(suiteName: locSuite))
        defer { locDefaults.removePersistentDomain(forName: locSuite) }
        let vmSuite = "locked-vouch-replay-vm-\(UUID().uuidString)"
        let vmDefaults = try XCTUnwrap(UserDefaults(suiteName: vmSuite))
        defer { vmDefaults.removePersistentDomain(forName: vmSuite) }

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: session,
            transport: transport,
            locationManager: LocationChannelManager(storage: locDefaults),
            userDefaults: vmDefaults,
            panicMediaWipe: {}
        )

        // The user meets and verifies the voucher during the locked session.
        session.applyAuthenticatedPeerState(
            fingerprint: voucherFingerprint,
            noisePublicKey: voucherNoiseKey,
            signingPublicKey: voucherSigningPrivate.publicKey.rawRepresentation,
            markPrivateMediaCapable: false
        )
        viewModel.verifyFingerprint(for: voucherShortID)

        let now = Date()
        var vouchedKeys: [String: Data] = [:]
        var attestations: [VouchAttestation] = []
        for fingerprint in [verifiedFingerprint, boundFingerprint, verifiedUnboundFingerprint, unknownFingerprint] {
            let vouchedKey = newSigningKey()
            vouchedKeys[fingerprint] = vouchedKey
            attestations.append(try XCTUnwrap(VouchAttestation.build(
                voucheeFingerprint: try XCTUnwrap(Data(hexString: fingerprint)),
                voucheeSigningKey: vouchedKey,
                timestampMs: UInt64(now.timeIntervalSince1970 * 1000),
                sign: { try? voucherSigningPrivate.signature(for: $0) }
            )))
        }
        let payload = try XCTUnwrap(VouchAttestation.encodeList(attestations))
        viewModel.vouchCoordinator.handleVouchPayload(from: voucherShortID, payload: payload, now: now)
        // The session cannot see the persisted state, so it binds every vouched key for now.
        for (fingerprint, vouchedKey) in vouchedKeys {
            XCTAssertEqual(session.authenticatedSigningPublicKey(forFingerprint: fingerprint), vouchedKey)
        }

        keychain.isLocked = false
        session.retryDeferredLoad()

        let nextLaunch = SecureIdentityStateManager(keychain)
        for manager in [session, nextLaunch] {
            XCTAssertEqual(manager.authenticatedSigningPublicKey(forFingerprint: verifiedFingerprint), verifiedKey)
            XCTAssertEqual(manager.signingPublicKey(forFingerprint: verifiedFingerprint), verifiedKey)
            XCTAssertEqual(manager.authenticatedSigningPublicKey(forFingerprint: boundFingerprint), boundKey)
            XCTAssertEqual(manager.signingPublicKey(forFingerprint: boundFingerprint), boundKey)
            XCTAssertFalse(manager.isVouched(fingerprint: boundFingerprint))
            XCTAssertNil(manager.authenticatedSigningPublicKey(forFingerprint: verifiedUnboundFingerprint))
            XCTAssertEqual(
                manager.authenticatedSigningPublicKey(forFingerprint: unknownFingerprint),
                vouchedKeys[unknownFingerprint]
            )
            XCTAssertTrue(manager.isVouched(fingerprint: unknownFingerprint))
        }
    }

    func test_lockedLaunch_authoritativeNoOpConfirmationOverridesProvisionalVouchOnRecovery() {
        let keychain = LockableIdentityKeychain()
        let noiseKey = Data(repeating: 0x71, count: 32)
        let fingerprint = noiseKey.sha256Fingerprint()
        let oldKey = Data(repeating: 0xAA, count: 32)
        let rotatedKey = Data(repeating: 0xBB, count: 32)

        let earlier = SecureIdentityStateManager(keychain)
        // Only a peer the user has a relationship with is saved.
        earlier.updateSocialIdentity(SocialIdentity(
            fingerprint: fingerprint,
            localPetname: "Al",
            claimedNickname: "alice",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        ))
        earlier.applyAuthenticatedPeerState(
            fingerprint: fingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: oldKey,
            markPrivateMediaCapable: false
        )
        earlier.forceSave()

        keychain.isLocked = true
        let session = SecureIdentityStateManager(keychain)
        // Provisional vouch + announce populate `rotatedKey` in the incomplete session cache.
        session.bindVouchedSigningPublicKey(rotatedKey, fingerprint: fingerprint)
        session.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: rotatedKey,
            claimedNickname: "alice"
        )
        // Authoritative Noise peer-state confirms `rotatedKey` (no-op against session cache).
        session.applyAuthenticatedPeerState(
            fingerprint: fingerprint,
            noisePublicKey: noiseKey,
            signingPublicKey: rotatedKey,
            markPrivateMediaCapable: false
        )

        keychain.isLocked = false
        session.retryDeferredLoad()

        XCTAssertEqual(session.authenticatedSigningPublicKey(forFingerprint: fingerprint), rotatedKey)
        XCTAssertEqual(session.signingPublicKey(forFingerprint: fingerprint), rotatedKey)
        let nextLaunch = SecureIdentityStateManager(keychain)
        XCTAssertEqual(nextLaunch.authenticatedSigningPublicKey(forFingerprint: fingerprint), rotatedKey)
        XCTAssertEqual(nextLaunch.signingPublicKey(forFingerprint: fingerprint), rotatedKey)
    }

    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

private final class FailingCacheSaveKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _shouldFailCacheSave: Bool
    private var _cacheSaveCount = 0
    private var storage: [String: Data] = [:]
    private var serviceStorage: [String: [String: Data]] = [:]

    init(shouldFailCacheSave: Bool = true) {
        self._shouldFailCacheSave = shouldFailCacheSave
    }

    func setShouldFailCacheSave(_ value: Bool) {
        lock.lock()
        _shouldFailCacheSave = value
        lock.unlock()
    }

    var cacheSaveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _cacheSaveCount
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        if key == "bitchat.identityCache.v2" {
            lock.lock()
            _cacheSaveCount += 1
            let shouldFail = _shouldFailCacheSave
            lock.unlock()
            if shouldFail {
                return false
            }
        }
        storage[key] = keyData
        return true
    }

    func getIdentityKey(forKey key: String) -> Data? {
        storage[key]
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        storage.removeValue(forKey: key)
        return true
    }

    func deleteAllKeychainData() -> Bool {
        storage.removeAll()
        serviceStorage.removeAll()
        return true
    }

    func secureClear(_ data: inout Data) {
        data = Data()
    }

    func verifyIdentityKeyExists() -> Bool {
        storage["identity_noiseStaticKey"] != nil
    }

    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        if let data = storage[key] {
            return .success(data)
        }
        return .itemNotFound
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        if saveIdentityKey(keyData, forKey: key) {
            return .success
        }
        return .otherError(OSStatus(-1))
    }

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        if serviceStorage[service] == nil {
            serviceStorage[service] = [:]
        }
        serviceStorage[service]?[key] = data
    }

    func load(key: String, service: String) -> Data? {
        serviceStorage[service]?[key]
    }

    func delete(key: String, service: String) {
        serviceStorage[service]?.removeValue(forKey: key)
    }

    func deleteAll(service: String) {
        serviceStorage.removeValue(forKey: service)
    }
}

/// A keychain that behaves like one before first unlock while `isLocked`:
/// identity reads report `.deviceLocked`, and saves and deletes fail.
private final class LockableIdentityKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _isLocked = false
    private var storage: [String: Data] = [:]
    private var serviceStorage: [String: [String: Data]] = [:]

    var isLocked: Bool {
        get { lock.withLock { _isLocked } }
        set { lock.withLock { _isLocked = newValue } }
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        lock.withLock {
            guard !_isLocked else { return false }
            storage[key] = keyData
            return true
        }
    }

    func getIdentityKey(forKey key: String) -> Data? {
        lock.withLock { _isLocked ? nil : storage[key] }
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        lock.withLock {
            guard !_isLocked else { return false }
            storage.removeValue(forKey: key)
            return true
        }
    }

    func deleteAllKeychainData() -> Bool {
        lock.withLock {
            guard !_isLocked else { return false }
            storage.removeAll()
            serviceStorage.removeAll()
            return true
        }
    }

    func secureClear(_ data: inout Data) {
        data = Data()
    }

    func verifyIdentityKeyExists() -> Bool {
        lock.withLock { storage["identity_noiseStaticKey"] != nil }
    }

    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        lock.withLock {
            if _isLocked { return .deviceLocked }
            if let data = storage[key] { return .success(data) }
            return .itemNotFound
        }
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        saveIdentityKey(keyData, forKey: key) ? .success : .otherError(OSStatus(-1))
    }

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        lock.withLock { serviceStorage[service, default: [:]][key] = data }
    }

    func load(key: String, service: String) -> Data? {
        lock.withLock { serviceStorage[service]?[key] }
    }

    func delete(key: String, service: String) {
        lock.withLock { _ = serviceStorage[service]?.removeValue(forKey: key) }
    }

    func deleteAll(service: String) {
        lock.withLock { _ = serviceStorage.removeValue(forKey: service) }
    }
}
