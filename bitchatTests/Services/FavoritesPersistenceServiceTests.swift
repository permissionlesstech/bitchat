import XCTest
import BitFoundation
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

    func test_decodeFailureAtLaunch_failsClosedWithoutRetryingOrOverwritingKeychain() throws {
        let peerAKey = Data((10..<42).map(UInt8.init))
        let peerBKey = Data((50..<82).map(UInt8.init))
        let peerCKey = Data((90..<122).map(UInt8.init))
        let peerDKey = Data((130..<162).map(UInt8.init))
        let peerBNpub = try NostrIdentity.generate().npub
        let peerDNpub = try NostrIdentity.generate().npub
        let backupRecord = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerDKey,
            peerNostrPublicKey: peerDNpub,
            peerNickname: "Dana",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        let invalidPayloads: [(name: String, data: Data)] = [
            ("corrupt JSON", Data("corrupt-favorites-payload".utf8)),
            ("truncated JSON", Data("[{\"peerNoisePublicKey\":".utf8)),
            ("empty data", Data()),
            ("object schema mismatch", Data("{\"favorites\":[]}".utf8)),
            ("element schema mismatch", Data("[{\"peerNoisePublicKey\":\"bad\",\"peerNickname\":123}]".utf8))
        ]

        for payload in invalidPayloads {
            let keychain = CountingKeychain()
            keychain.seed(payload.data, key: storageKey, service: serviceKey)

            let service = FavoritesPersistenceService(keychain: keychain)
            XCTAssertTrue(service.favorites.isEmpty, payload.name)
            XCTAssertEqual(keychain.loadWithResultCallCount, 1, payload.name)
            XCTAssertEqual(keychain.saveCallCount, 0, payload.name)

            XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerAKey, peerNickname: "Alice"), payload.name)
            XCTAssertTrue(service.establishMutualFavorite(
                peerNoisePublicKey: peerBKey,
                peerNostrPublicKey: peerBNpub,
                peerNickname: "Bob"
            ), payload.name)
            service.updatePeerFavoritedUs(peerNoisePublicKey: peerCKey, favorited: true, peerNickname: "Carol")
            XCTAssertTrue(service.importBackupRelationships([]), payload.name)
            XCTAssertFalse(service.importBackupRelationships([backupRecord]), payload.name)
            XCTAssertTrue(service.isMutualFavorite(peerDKey), payload.name)
            XCTAssertEqual(service.getFavoriteStatus(for: peerDKey)?.peerNickname, "Dana", payload.name)
            service.removeFavorite(peerNoisePublicKey: peerAKey)
            service.clearFavoriteRelationship(peerNoisePublicKey: peerBKey)

            XCTAssertEqual(keychain.storedData(key: storageKey, service: serviceKey), payload.data, payload.name)
            XCTAssertEqual(keychain.saveCallCount, 0, payload.name)

            service.retryDeferredLoad()
            XCTAssertEqual(keychain.loadWithResultCallCount, 1, payload.name)
            XCTAssertEqual(keychain.saveCallCount, 0, payload.name)
            XCTAssertEqual(keychain.storedData(key: storageKey, service: serviceKey), payload.data, payload.name)
        }
    }

    func test_lockedBootUnlockWithCorruptData_keepsLoadUnavailableAndStopsRetrying() throws {
        let keychain = CountingKeychain()
        let corruptData = Data("corrupt-favorites-payload".utf8)
        keychain.seed(corruptData, key: storageKey, service: serviceKey)
        keychain.simulatedGenericReadError = .deviceLocked

        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertTrue(service.favorites.isEmpty)
        XCTAssertEqual(keychain.loadWithResultCallCount, 1)

        let peerAKey = Data((10..<42).map(UInt8.init))
        let peerBKey = Data((50..<82).map(UInt8.init))
        let peerCKey = Data((90..<122).map(UInt8.init))
        let peerDKey = Data((130..<162).map(UInt8.init))
        let peerEKey = Data((170..<202).map(UInt8.init))

        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerAKey, peerNickname: "Alice"))
        service.updatePeerFavoritedUs(peerNoisePublicKey: peerBKey, favorited: true, peerNickname: "Bob")

        keychain.simulatedGenericReadError = nil
        service.retryDeferredLoad()
        XCTAssertEqual(keychain.loadWithResultCallCount, 2)
        XCTAssertEqual(keychain.saveCallCount, 0)
        XCTAssertEqual(keychain.storedData(key: storageKey, service: serviceKey), corruptData)

        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerCKey, peerNickname: "Carol"))
        XCTAssertEqual(keychain.saveCallCount, 0)
        XCTAssertEqual(keychain.storedData(key: storageKey, service: serviceKey), corruptData)

        // Swapping in valid bytes after decode failure must not trigger another read or replay.
        let validRecord = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerDKey,
            peerNostrPublicKey: nil,
            peerNickname: "Dana",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        let validData = try JSONEncoder().encode([validRecord])
        keychain.seed(validData, key: storageKey, service: serviceKey)

        service.retryDeferredLoad()
        XCTAssertEqual(keychain.loadWithResultCallCount, 2)
        XCTAssertEqual(keychain.saveCallCount, 0)
        XCTAssertNil(service.getFavoriteStatus(for: peerDKey))
        XCTAssertEqual(keychain.storedData(key: storageKey, service: serviceKey), validData)

        service.clearAllFavorites()
        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerEKey, peerNickname: "Eve"))
        let persisted = try XCTUnwrap(keychain.storedData(key: storageKey, service: serviceKey))
        let decoded = try JSONDecoder().decode([FavoritesPersistenceService.FavoriteRelationship].self, from: persisted)
        XCTAssertEqual(decoded.map(\.peerNoisePublicKey), [peerEKey])
    }

    func test_clearAllFavoritesAfterDecodeFailure_restoresPersistence() throws {
        let keychain = CountingKeychain()
        let corruptData = Data("corrupt-favorites-payload".utf8)
        keychain.seed(corruptData, key: storageKey, service: serviceKey)

        let service = FavoritesPersistenceService(keychain: keychain)
        let peerAKey = Data((10..<42).map(UInt8.init))

        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerAKey, peerNickname: "Alice"))
        XCTAssertEqual(keychain.saveCallCount, 0)
        XCTAssertEqual(keychain.storedData(key: storageKey, service: serviceKey), corruptData)

        service.clearAllFavorites()
        XCTAssertTrue(service.favorites.isEmpty)
        XCTAssertNil(keychain.storedData(key: storageKey, service: serviceKey))

        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerAKey, peerNickname: "Alice"))
        XCTAssertEqual(keychain.saveCallCount, 1)
        let persisted = try XCTUnwrap(keychain.storedData(key: storageKey, service: serviceKey))
        let decoded = try JSONDecoder().decode([FavoritesPersistenceService.FavoriteRelationship].self, from: persisted)
        XCTAssertEqual(decoded.map(\.peerNoisePublicKey), [peerAKey])
    }

    func test_validJSONWithNeedsCleanup_migratesAndSavesOnce() throws {
        let keychain = CountingKeychain()
        let peerAKey = Data((10..<42).map(UInt8.init))
        let peerBKey = Data((50..<82).map(UInt8.init))
        let older = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerAKey,
            peerNostrPublicKey: nil,
            peerNickname: "Older",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        let newer = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: peerAKey,
            peerNostrPublicKey: nil,
            peerNickname: "Newer",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 120),
            lastUpdated: Date(timeIntervalSince1970: 200)
        )
        let invalidLength = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: Data(repeating: 0xAA, count: 16),
            peerNostrPublicKey: nil,
            peerNickname: "Invalid",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 150),
            lastUpdated: Date(timeIntervalSince1970: 150)
        )
        let encoded = try JSONEncoder().encode([older, newer, invalidLength])
        keychain.seed(encoded, key: storageKey, service: serviceKey)

        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertEqual(service.favorites.count, 1)
        XCTAssertEqual(service.getFavoriteStatus(for: peerAKey)?.peerNickname, "Newer")
        XCTAssertEqual(keychain.loadWithResultCallCount, 1)
        XCTAssertEqual(keychain.saveCallCount, 1)

        service.retryDeferredLoad()
        XCTAssertEqual(keychain.loadWithResultCallCount, 1)

        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerBKey, peerNickname: "Bob"))
        XCTAssertEqual(keychain.saveCallCount, 2)
        let persisted = try XCTUnwrap(keychain.storedData(key: storageKey, service: serviceKey))
        let decoded = try JSONDecoder().decode([FavoritesPersistenceService.FavoriteRelationship].self, from: persisted)
        XCTAssertEqual(decoded.count, 2)
    }
}

private final class CountingKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let base = MockKeychain()
    private var _loadWithResultCallCount = 0
    private var _saveCallCount = 0

    var loadWithResultCallCount: Int { lock.withLock { _loadWithResultCallCount } }
    var saveCallCount: Int { lock.withLock { _saveCallCount } }
    var simulatedGenericReadError: KeychainReadResult? {
        get { base.simulatedGenericReadError }
        set { base.simulatedGenericReadError = newValue }
    }

    func seed(_ data: Data, key: String, service: String) { base.save(key: key, data: data, service: service, accessible: nil) }
    func storedData(key: String, service: String) -> Data? { base.load(key: key, service: service) }
    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool { base.saveIdentityKey(keyData, forKey: key) }
    func getIdentityKey(forKey key: String) -> Data? { base.getIdentityKey(forKey: key) }
    func deleteIdentityKey(forKey key: String) -> Bool { base.deleteIdentityKey(forKey: key) }
    func deleteIdentityKeys(withPrefix prefix: String) -> Bool { base.deleteIdentityKeys(withPrefix: prefix) }
    func deleteAllKeychainData() -> Bool { base.deleteAllKeychainData() }
    func secureClear(_ data: inout Data) { base.secureClear(&data) }
    func verifyIdentityKeyExists() -> Bool { base.verifyIdentityKeyExists() }
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult { base.getIdentityKeyWithResult(forKey: key) }
    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult { base.saveIdentityKeyWithResult(keyData, forKey: key) }
    func load(key: String, service: String) -> Data? { base.load(key: key, service: service) }
    func delete(key: String, service: String) { base.delete(key: key, service: service) }
    func deleteAll(service: String) { base.deleteAll(service: service) }

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        lock.withLock { _saveCallCount += 1 }
        base.save(key: key, data: data, service: service, accessible: accessible)
    }

    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        lock.withLock { _loadWithResultCallCount += 1 }
        return base.loadWithResult(key: key, service: service)
    }
}
