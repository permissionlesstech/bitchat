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

    func test_decodeFailureAtLaunch_blocksWritesAndRetries() {
        let keychain = MockKeychain()
        let corruptData = Data("not-valid-favorites-json".utf8)
        keychain.save(key: storageKey, data: corruptData, service: serviceKey, accessible: nil)
        let savesBeforeInit = keychain.saveCallCount
        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertFalse(service.hasLoadedFavorites)

        let peerKey = Data(repeating: 0x01, count: 32)
        XCTAssertTrue(service.addFavorite(peerNoisePublicKey: peerKey, peerNickname: "Alice"))
        XCTAssertTrue(service.isFavorite(peerKey))
        XCTAssertEqual(keychain.saveCallCount, savesBeforeInit)
        XCTAssertEqual(keychain.load(key: storageKey, service: serviceKey), corruptData)
        let loadsBeforeRetry = keychain.loadCallCount
        service.retryDeferredLoad()
        XCTAssertEqual(keychain.loadCallCount, loadsBeforeRetry)
    }

    func test_lockedBoot_decodeFailureStopsRetriesUntilClear() {
        let keychain = MockKeychain()
        let corruptData = Data("{\"corrupt\":true}".utf8)
        keychain.save(key: storageKey, data: corruptData, service: serviceKey, accessible: nil)
        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        service.addFavorite(peerNoisePublicKey: Data(repeating: 0x11, count: 32), peerNickname: "QueuedWhileLocked")

        keychain.simulatedGenericReadError = nil
        let loadsBeforeFirstRetry = keychain.loadCallCount
        service.retryDeferredLoad()
        XCTAssertEqual(keychain.loadCallCount, loadsBeforeFirstRetry + 1)
        XCTAssertFalse(service.hasLoadedFavorites)
        let savesBeforePostRetry = keychain.saveCallCount
        service.addFavorite(peerNoisePublicKey: Data(repeating: 0x22, count: 32), peerNickname: "AfterDecodeFailure")
        XCTAssertEqual(keychain.saveCallCount, savesBeforePostRetry)
        XCTAssertEqual(keychain.load(key: storageKey, service: serviceKey), corruptData)
        let loadsBeforeSecondRetry = keychain.loadCallCount
        service.retryDeferredLoad()
        XCTAssertEqual(keychain.loadCallCount, loadsBeforeSecondRetry)

        service.clearAllFavorites()
        XCTAssertTrue(service.hasLoadedFavorites)
        let freshKey = Data(repeating: 0x33, count: 32)
        service.addFavorite(peerNoisePublicKey: freshKey, peerNickname: "Fresh")
        let reloaded = FavoritesPersistenceService(keychain: keychain)
        XCTAssertTrue(reloaded.hasLoadedFavorites)
        XCTAssertEqual(reloaded.favorites.count, 1)
        XCTAssertEqual(reloaded.getFavoriteStatus(for: freshKey)?.peerNickname, "Fresh")
    }

    func test_importBackupRelationships_recoversOnlyWithEligibleRecords() throws {
        let keychain = MockKeychain()
        let corruptData = Data("corrupt-favorites-payload".utf8)
        keychain.save(key: storageKey, data: corruptData, service: serviceKey, accessible: nil)
        let service = FavoritesPersistenceService(keychain: keychain)
        let savesBeforeIneligible = keychain.saveCallCount
        service.importBackupRelationships([])
        service.importBackupRelationships([
            makeRelationship(Data(repeating: 0xAA, count: 16), "ShortKey", isFavorite: true, theyFavoritedUs: false),
            makeRelationship(Data(repeating: 0x44, count: 32), "Inactive", isFavorite: false, theyFavoritedUs: false)
        ])
        XCTAssertFalse(service.hasLoadedFavorites)
        XCTAssertEqual(keychain.saveCallCount, savesBeforeIneligible)
        XCTAssertEqual(keychain.load(key: storageKey, service: serviceKey), corruptData)

        let importedKey = Data(repeating: 0x55, count: 32)
        service.importBackupRelationships([makeRelationship(importedKey, "InboundPeer", isFavorite: false, theyFavoritedUs: true)])
        XCTAssertTrue(service.hasLoadedFavorites)
        let reloaded = FavoritesPersistenceService(keychain: keychain)
        let recovered = try XCTUnwrap(reloaded.getFavoriteStatus(for: importedKey))
        XCTAssertTrue(reloaded.hasLoadedFavorites)
        XCTAssertEqual(recovered.peerNickname, "InboundPeer")
        XCTAssertFalse(recovered.isFavorite)
        XCTAssertTrue(recovered.theyFavoritedUs)

        let laterKey = Data(repeating: 0x66, count: 32)
        service.addFavorite(peerNoisePublicKey: laterKey, peerNickname: "LaterPeer")
        let reloadedAfterMutation = FavoritesPersistenceService(keychain: keychain)
        XCTAssertEqual(reloadedAfterMutation.favorites.count, 2)
        XCTAssertEqual(reloadedAfterMutation.getFavoriteStatus(for: laterKey)?.peerNickname, "LaterPeer")
    }

    func test_importBackupRelationships_retriesPendingLoadBeforeMerging() throws {
        let keychain = MockKeychain()
        let (keyA, keyB, keyC) = (Data(repeating: 0x0A, count: 32), Data(repeating: 0x0B, count: 32), Data(repeating: 0x0C, count: 32))
        let durableA = makeRelationship(keyA, "DurableA", isFavorite: true, theyFavoritedUs: false)
        keychain.save(key: storageKey, data: try JSONEncoder().encode([durableA]), service: serviceKey, accessible: nil)

        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        XCTAssertFalse(service.hasLoadedFavorites)
        let savesWhileLocked = keychain.saveCallCount
        service.importBackupRelationships([makeRelationship(keyB, "ImportedB", isFavorite: true, theyFavoritedUs: true)])
        XCTAssertEqual(keychain.saveCallCount, savesWhileLocked)
        XCTAssertFalse(service.hasLoadedFavorites)
        XCTAssertEqual(service.getFavoriteStatus(for: keyB)?.peerNickname, "ImportedB")

        keychain.simulatedGenericReadError = nil
        service.importBackupRelationships([makeRelationship(keyC, "ImportedC", isFavorite: false, theyFavoritedUs: true)])
        XCTAssertTrue(service.hasLoadedFavorites)
        XCTAssertEqual(service.favorites.count, 3)
        XCTAssertEqual([keyA, keyB, keyC].map { service.getFavoriteStatus(for: $0)?.peerNickname }, ["DurableA", "ImportedB", "ImportedC"])

        let reloaded = FavoritesPersistenceService(keychain: keychain)
        XCTAssertEqual(reloaded.favorites.count, 3)
        let (reA, reB, reC) = (try XCTUnwrap(reloaded.getFavoriteStatus(for: keyA)), try XCTUnwrap(reloaded.getFavoriteStatus(for: keyB)), try XCTUnwrap(reloaded.getFavoriteStatus(for: keyC)))
        XCTAssertTrue(reA.isFavorite && !reA.theyFavoritedUs && reB.isMutual && !reC.isFavorite && reC.theyFavoritedUs)
    }

    private func makeRelationship(_ key: Data, _ nickname: String, isFavorite: Bool, theyFavoritedUs: Bool) -> FavoritesPersistenceService.FavoriteRelationship {
        FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: key, peerNostrPublicKey: nil, peerNickname: nickname,
            isFavorite: isFavorite, theyFavoritedUs: theyFavoritedUs,
            favoritedAt: Date(timeIntervalSince1970: 100), lastUpdated: Date(timeIntervalSince1970: 100)
        )
    }
}
