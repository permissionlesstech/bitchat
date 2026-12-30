import XCTest
import BitFoundation
import Observation
@testable import bitchat

@MainActor
final class FavoritesPersistenceServiceTests: XCTestCase {
    private let storageKey = "chat.bitchat.favorites"
    private let serviceKey = "chat.bitchat.favorites"

    func test_addFavorite_persistsAndPostsNotification() throws {
        let keychain = MockKeychain()
        let service = FavoritesPersistenceService(keychain: keychain)
        let peerKey = Data((0..<32).map(UInt8.init))
        let aliceNpub = try NostrIdentity.generate().npub
        let expectation = expectation(forNotification: .favoriteStatusChanged, object: nil)

        let added = service.addFavorite(peerNoisePublicKey: peerKey, peerNostrPublicKey: aliceNpub, peerNickname: "Alice")

        wait(for: [expectation], timeout: TestConstants.settleTimeout)
        XCTAssertTrue(added)
        XCTAssertTrue(service.isFavorite(peerKey))
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNickname, "Alice")
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNostrPublicKey, aliceNpub)
        XCTAssertNotNil(keychain.load(key: storageKey, service: serviceKey))
    }

    func test_addFavorite_rejectsInvalidNoiseKeyAndInvalidNpubAndPreservesNickname() throws {
        let service = FavoritesPersistenceService(keychain: MockKeychain())

        XCTAssertFalse(service.addFavorite(peerNoisePublicKey: Data(), peerNickname: "Empty"))
        XCTAssertFalse(service.addFavorite(peerNoisePublicKey: Data(repeating: 0x11, count: 16), peerNickname: "Short"))
        XCTAssertTrue(service.favorites.isEmpty)

        let peerKey = Data((10..<42).map(UInt8.init))
        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerKey, peerNostrPublicKey: "npub1notvalidbech32", peerNickname: "Alice"))
        XCTAssertNil(service.getFavoriteStatus(for: peerKey)?.peerNostrPublicKey)

        // Unknown/empty nickname must not clobber a real stored nickname.
        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerKey, peerNickname: "Unknown"))
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNickname, "Alice")
        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerKey, peerNickname: ""))
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNickname, "Alice")
    }

    func test_removeFavorite_preservesRelationshipWhenPeerStillFavoritesUs() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((32..<64).map(UInt8.init))

        service.updatePeerFavoritedUs(peerNoisePublicKey: peerKey, favorited: true, peerNickname: "Bob")
        service.addFavorite(peerNoisePublicKey: peerKey, peerNickname: "Bob")
        service.removeFavorite(peerNoisePublicKey: peerKey)

        let relationship = service.getFavoriteStatus(for: peerKey)
        XCTAssertNotNil(relationship)
        XCTAssertEqual(relationship?.peerNickname, "Bob")
        XCTAssertFalse(relationship?.isFavorite ?? true)
        XCTAssertTrue(relationship?.theyFavoritedUs ?? false)
    }

    func test_updatePeerFavoritedUs_removesRelationshipWhenNeitherSideFavorites() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((64..<96).map(UInt8.init))

        service.updatePeerFavoritedUs(peerNoisePublicKey: peerKey, favorited: true, peerNickname: "Carol")
        XCTAssertNotNil(service.getFavoriteStatus(for: peerKey))

        service.updatePeerFavoritedUs(peerNoisePublicKey: peerKey, favorited: false, peerNickname: "Carol")

        XCTAssertNil(service.getFavoriteStatus(for: peerKey))
        XCTAssertFalse(service.isMutualFavorite(peerKey))
    }

    func test_updatePeerFavoritedUs_keepsStoredNicknameOverUnknownPlaceholder() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((128..<160).map(UInt8.init))

        service.addFavorite(peerNoisePublicKey: peerKey, peerNickname: "Erin")

        // A notification arriving before the peer is known passes "Unknown".
        service.updatePeerFavoritedUs(peerNoisePublicKey: peerKey, favorited: true, peerNickname: "Unknown")
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNickname, "Erin")

        // A real nickname still updates the stored one.
        service.updatePeerFavoritedUs(peerNoisePublicKey: peerKey, favorited: true, peerNickname: "Erin2")
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNickname, "Erin2")
    }

    func test_getFavoriteStatus_forPeerID_returnsMutualFavorite() throws {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((96..<128).map(UInt8.init))
        let danNpub = try NostrIdentity.generate().npub

        service.addFavorite(peerNoisePublicKey: peerKey, peerNostrPublicKey: danNpub, peerNickname: "Dan")
        service.updatePeerFavoritedUs(peerNoisePublicKey: peerKey, favorited: true, peerNickname: "Dan")

        let relationship = service.getFavoriteStatus(forPeerID: PeerID(publicKey: peerKey))
        XCTAssertEqual(relationship?.peerNickname, "Dan")
        XCTAssertTrue(service.isMutualFavorite(peerKey))
    }

    func test_init_deduplicatesPersistedRelationshipsByPublicKey() throws {
        let keychain = MockKeychain()
        let peerKey = Data((128..<160).map(UInt8.init))
        let olderNpub = try NostrIdentity.generate().npub
        let older = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerKey,
            peerNostrPublicKey: olderNpub,
            peerNickname: "Older",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        // Newer record has updated flags (mutual) but nil npub — dedup must
        // keep the newer record's flags while backfilling the older npub.
        let newer = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerKey,
            peerNostrPublicKey: nil,
            peerNickname: "Newer",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 120),
            lastUpdated: Date(timeIntervalSince1970: 200)
        )
        let encoded = try JSONEncoder().encode([older, newer])
        keychain.save(key: storageKey, data: encoded, service: serviceKey, accessible: nil)

        let service = FavoritesPersistenceService(keychain: keychain)

        XCTAssertEqual(service.favorites.count, 1)
        let merged = try XCTUnwrap(service.getFavoriteStatus(for: peerKey))
        XCTAssertEqual(merged.peerNickname, "Newer")
        XCTAssertEqual(merged.peerNostrPublicKey, olderNpub)
        XCTAssertTrue(merged.isMutual)
        XCTAssertEqual(merged.favoritedAt, Date(timeIntervalSince1970: 100))

        let cleaned = try XCTUnwrap(keychain.load(key: storageKey, service: serviceKey))
        let decoded = try JSONDecoder().decode([FavoritesPersistenceService.FavoriteRelationship].self, from: cleaned)
        XCTAssertEqual(decoded.count, 1)
    }

    func test_noisePublicKey_indexesBothNpubAndHexKeys() throws {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((160..<192).map(UInt8.init))
        let identity = try NostrIdentity.generate()

        service.addFavorite(
            peerNoisePublicKey: peerKey,
            peerNostrPublicKey: identity.npub,
            peerNickname: "Frank"
        )

        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: identity.npub), peerKey)
        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: identity.publicKeyHex), peerKey)
        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: identity.publicKeyHex.uppercased()), peerKey)

        service.removeFavorite(peerNoisePublicKey: peerKey)
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: identity.npub))
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: identity.publicKeyHex))
    }

    func test_lockedBoot_doesNotOverwriteExistingFavoritesOnLaterMutation() throws {
        let keychain = MockKeychain()
        let existingKey = Data((200..<232).map(UInt8.init))
        let existingNpub = try NostrIdentity.generate().npub
        let existing = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: existingKey,
            peerNostrPublicKey: existingNpub,
            peerNickname: "Existing",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        let encoded = try JSONEncoder().encode([existing])
        keychain.save(key: storageKey, data: encoded, service: serviceKey, accessible: nil)

        // Launch while locked: load fails with .deviceLocked.
        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertTrue(service.favorites.isEmpty)

        // A mutation during locked boot must NOT overwrite the existing keychain entry.
        let newKey = Data((220..<252).map(UInt8.init))
        service.addFavorite(peerNoisePublicKey: newKey, peerNickname: "NewDuringLock")

        keychain.simulatedGenericReadError = nil
        let reloadedBeforeRecovery = FavoritesPersistenceService(keychain: keychain)
        XCTAssertEqual(reloadedBeforeRecovery.favorites.count, 1)
        XCTAssertEqual(reloadedBeforeRecovery.getFavoriteStatus(for: existingKey)?.peerNickname, "Existing")

        // Once protected data unlocks, retryDeferredLoad recovers durable
        // favorites AND merges + persists the in-session mutation.
        service.retryDeferredLoad()
        XCTAssertEqual(service.favorites.count, 2)
        XCTAssertEqual(service.getFavoriteStatus(for: existingKey)?.peerNickname, "Existing")
        XCTAssertEqual(service.getFavoriteStatus(for: newKey)?.peerNickname, "NewDuringLock")

        let reloadedAfterRecovery = FavoritesPersistenceService(keychain: keychain)
        XCTAssertEqual(reloadedAfterRecovery.favorites.count, 2)
    }

    /// Without saved favorites, only `hasLoadedFavorites` changes after the unlock.
    /// The identity store waits for it before it removes strangers.
    func test_lockedBoot_withoutSavedFavorites_signalsThatTheyHaveLoaded() {
        let keychain = MockKeychain()
        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertFalse(service.hasLoadedFavorites)
        let signal = expectation(description: "hasLoadedFavorites changes")
        withObservationTracking {
            _ = service.hasLoadedFavorites
        } onChange: {
            signal.fulfill()
        }

        keychain.simulatedGenericReadError = nil
        service.retryDeferredLoad()

        wait(for: [signal], timeout: TestConstants.settleTimeout)
        XCTAssertTrue(service.hasLoadedFavorites)
    }

    /// Replaying deferred mutations during locked boot must preserve durable
    /// fields that were NOT modified during the locked window (e.g., receiving
    /// `[FAVORITED]` from an already-favorited peer must upgrade to mutual,
    /// not overwrite `isFavorite` with `false`; and receiving `[UNFAVORITED]`
    /// must clear `theyFavoritedUs`).
    func test_lockedBoot_replaysPeerFavoriteNotificationsWithoutClobberingDurableFlags() throws {
        let keychain = MockKeychain()
        let peerAKey = Data((10..<42).map(UInt8.init))
        let peerBKey = Data((50..<82).map(UInt8.init))
        let peerANpub = try NostrIdentity.generate().npub
        let peerBNpub = try NostrIdentity.generate().npub
        let durableRecords = [
            FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: peerAKey,
                peerNostrPublicKey: nil,
                peerNickname: "Alice",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 100),
                lastUpdated: Date(timeIntervalSince1970: 100)
            ),
            FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: peerBKey,
                peerNostrPublicKey: peerBNpub,
                peerNickname: "Bob",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(timeIntervalSince1970: 100),
                lastUpdated: Date(timeIntervalSince1970: 100)
            )
        ]
        keychain.save(
            key: storageKey,
            data: try JSONEncoder().encode(durableRecords),
            service: serviceKey,
            accessible: nil
        )

        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertTrue(service.favorites.isEmpty)

        // While locked, Alice sends [FAVORITED] and Bob sends [UNFAVORITED].
        service.updatePeerFavoritedUs(
            peerNoisePublicKey: peerAKey,
            favorited: true,
            peerNickname: "Unknown",
            peerNostrPublicKey: peerANpub
        )
        service.updatePeerFavoritedUs(
            peerNoisePublicKey: peerBKey,
            favorited: false,
            peerNickname: "Bob"
        )

        keychain.simulatedGenericReadError = nil
        service.retryDeferredLoad()

        let recoveredA = try XCTUnwrap(service.getFavoriteStatus(for: peerAKey))
        XCTAssertTrue(recoveredA.isFavorite)
        XCTAssertTrue(recoveredA.theyFavoritedUs)
        XCTAssertTrue(recoveredA.isMutual)
        XCTAssertEqual(recoveredA.peerNickname, "Alice")
        XCTAssertEqual(recoveredA.peerNostrPublicKey, peerANpub)

        let recoveredB = try XCTUnwrap(service.getFavoriteStatus(for: peerBKey))
        XCTAssertTrue(recoveredB.isFavorite)
        XCTAssertFalse(recoveredB.theyFavoritedUs)
        XCTAssertFalse(recoveredB.isMutual)
        XCTAssertEqual(recoveredB.peerNostrPublicKey, peerBNpub)
    }

    func test_establishMutualFavorite_atomicallySetsBothSides() throws {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((1..<33).map(UInt8.init))
        let npub = try NostrIdentity.generate().npub

        XCTAssertTrue(service.establishMutualFavorite(
            peerNoisePublicKey: peerKey,
            peerNostrPublicKey: npub,
            peerNickname: "Grace"
        ))
        XCTAssertTrue(service.isMutualFavorite(peerKey))
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNostrPublicKey, npub)
    }

    private static let vectorNpub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
    private static let vectorPublicKeyHex = "7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e"
    private static let vectorMalleatedNpub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8pl6x5k6"
    private static let vectorWrongHRPNsec = "nsec10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qw6eqda"
    private static let vectorShortNpub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dmup82t8f"

    func test_nostrKeyHelpers_canonicalizeValidKeysAndRejectMixedCaseOrNonZeroPadding() {
        let canonical = Self.vectorNpub
        let canonicalHex = Self.vectorPublicKeyHex
        let mixedHex = String(canonicalHex.prefix(32)).uppercased() + canonicalHex.suffix(32)

        for valid in [canonical, "  \(canonical.uppercased())  ", canonicalHex, mixedHex] {
            XCTAssertEqual(FavoritesPersistenceService.normalizeNostrNpub(valid), canonical)
            XCTAssertEqual(FavoritesPersistenceService.nostrPubkeyHex(from: valid), canonicalHex)
        }

        let invalidKeys = [
            Self.vectorMalleatedNpub,
            "Npub" + canonical.dropFirst(4),
            "NPUB" + canonical.dropFirst(4),
            "npub1" + canonical.dropFirst(5).uppercased()
        ]
        for invalid in invalidKeys {
            XCTAssertNil(FavoritesPersistenceService.normalizeNostrNpub(invalid))
            XCTAssertNil(FavoritesPersistenceService.nostrPubkeyHex(from: invalid))
        }
    }

    func test_noisePublicKey_acceptsAllUppercaseAndRejectsMixedCaseOrMalleatedNpubs() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let peerKey = Data((40..<72).map(UInt8.init))
        let canonical = Self.vectorNpub
        let malleated = Self.vectorMalleatedNpub

        service.addFavorite(
            peerNoisePublicKey: peerKey,
            peerNostrPublicKey: "  \(canonical.uppercased())  ",
            peerNickname: "Heidi"
        )

        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNostrPublicKey, canonical)
        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: canonical), peerKey)
        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: "  \(canonical.uppercased())  "), peerKey)
        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: Self.vectorPublicKeyHex.uppercased()), peerKey)
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: "Npub" + canonical.dropFirst(4)))
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: "NPUB" + canonical.dropFirst(4)))
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: malleated))

        // Invalid incoming key must not overwrite the existing canonical npub.
        service.addFavorite(peerNoisePublicKey: peerKey, peerNostrPublicKey: malleated, peerNickname: "Heidi")
        XCTAssertEqual(service.getFavoriteStatus(for: peerKey)?.peerNostrPublicKey, canonical)
    }

    func test_loadFavorites_migratesLegacyKeysAndClearsInvalidPersistedKeys() throws {
        let keychain = MockKeychain()
        let now = Date(timeIntervalSince1970: 500)
        let idHex = try NostrIdentity.generate()
        let idMixed = try NostrIdentity.generate()
        let mixed = "Npub" + idMixed.npub.dropFirst(4)
        let mixedAndPadded = "  Npub" + Self.vectorMalleatedNpub.dropFirst(4) + "  "
        let badChecksum = String(Self.vectorNpub.dropLast()) + "q"
        let entries: [(Data, String, String, String?)] = [
            (Data((1..<33).map(UInt8.init)), "  \(Self.vectorNpub.uppercased())  ", "Upper", Self.vectorNpub),
            (Data((33..<65).map(UInt8.init)), idHex.publicKeyHex.uppercased(), "Hex", idHex.npub),
            (Data((65..<97).map(UInt8.init)), Self.vectorMalleatedNpub, "Padded", Self.vectorNpub),
            (Data((97..<129).map(UInt8.init)), mixed, "Mixed", idMixed.npub),
            (Data((129..<161).map(UInt8.init)), mixedAndPadded, "MixedPadded", Self.vectorNpub),
            (Data((161..<193).map(UInt8.init)), badChecksum, "BadChecksum", nil),
            (Data((193..<225).map(UInt8.init)), Self.vectorWrongHRPNsec, "WrongHRP", nil),
            (Data(repeating: 0xFE, count: 32), Self.vectorShortNpub, "Short", nil)
        ]
        let records = entries.map { key, stored, name, _ in
            FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: key,
                peerNostrPublicKey: stored,
                peerNickname: name,
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: now,
                lastUpdated: now
            )
        }
        keychain.save(key: storageKey, data: try JSONEncoder().encode(records), service: serviceKey, accessible: nil)

        let service = FavoritesPersistenceService(keychain: keychain)
        let persistedData = try XCTUnwrap(keychain.load(key: storageKey, service: serviceKey))
        let persisted = try JSONDecoder().decode([FavoritesPersistenceService.FavoriteRelationship].self, from: persistedData)
        let byKey = Dictionary(uniqueKeysWithValues: persisted.map { ($0.peerNoisePublicKey, $0) })

        for (key, _, _, expected) in entries {
            let inMemory = try XCTUnwrap(service.getFavoriteStatus(for: key))
            let stored = try XCTUnwrap(byKey[key])
            XCTAssertEqual(inMemory.peerNostrPublicKey, expected)
            XCTAssertEqual(stored.peerNostrPublicKey, expected)
        }
        XCTAssertEqual(service.noisePublicKey(forNostrPubkey: idMixed.npub), Data((97..<129).map(UInt8.init)))
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: Self.vectorMalleatedNpub))
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: mixed))
        XCTAssertNil(service.noisePublicKey(forNostrPubkey: mixedAndPadded))
    }
}
