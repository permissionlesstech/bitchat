//
// FavoritesInboundOnlyBoundTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Testing
@testable import bitchat

/// A peer can tell this device that it favorited the user. When the user has
/// not favorited that peer, the record is the peer's doing alone, so the
/// store keeps only a bounded number of them.
@Suite("Favorites: records of peers the user has not favorited")
@MainActor
struct FavoritesInboundOnlyBoundTests {
    private typealias Relationship = FavoritesPersistenceService.FavoriteRelationship

    private static let storageKey = "chat.bitchat.favorites"
    private static let limit = FavoritesPersistenceService.maxInboundOnlyRelationships

    private func noiseKey(_ index: Int) -> Data {
        var key = Data(repeating: 0, count: 32)
        key[0] = UInt8(index & 0xFF)
        key[1] = UInt8((index >> 8) & 0xFF)
        return key
    }

    private func relationship(
        _ index: Int,
        isFavorite: Bool,
        theyFavoritedUs: Bool,
        updatedAt seconds: TimeInterval,
        npub: String? = nil
    ) -> Relationship {
        Relationship(
            peerNoisePublicKey: noiseKey(index),
            peerNostrPublicKey: npub,
            peerNickname: "peer\(index)",
            isFavorite: isFavorite,
            theyFavoritedUs: theyFavoritedUs,
            favoritedAt: Date(timeIntervalSince1970: seconds),
            lastUpdated: Date(timeIntervalSince1970: seconds)
        )
    }

    private func inboundOnly(_ service: FavoritesPersistenceService) -> [Relationship] {
        service.favorites.values.filter { $0.theyFavoritedUs && !$0.isFavorite }
    }

    @Test("Senders the user has not favorited are recorded only up to a bound")
    func sendersTheUserHasNotFavoritedAreBounded() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let favorite = noiseKey(10_000)
        let mutual = noiseKey(10_001)
        service.addFavorite(peerNoisePublicKey: favorite, peerNickname: "favorite")
        service.establishMutualFavorite(peerNoisePublicKey: mutual, peerNostrPublicKey: nil, peerNickname: "mutual")

        for index in 0..<200 {
            service.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey(index), favorited: true, peerNickname: "anon")
        }

        #expect(inboundOnly(service).count == Self.limit)
        #expect(service.getFavoriteStatus(for: noiseKey(199))?.theyFavoritedUs == true)
        #expect(service.isFavorite(favorite))
        #expect(service.isMutualFavorite(mutual))
    }

    @Test("Records that an earlier build saved are cut to the bound at launch, oldest first")
    func savedRecordsAreCutToTheBoundAtLaunch() throws {
        let keychain = MockKeychain()
        var saved = (0..<300).map {
            relationship($0, isFavorite: false, theyFavoritedUs: true, updatedAt: 1_000 + TimeInterval($0))
        }
        saved.append(relationship(10_000, isFavorite: true, theyFavoritedUs: false, updatedAt: 1))
        saved.append(relationship(10_001, isFavorite: true, theyFavoritedUs: true, updatedAt: 2))
        keychain.save(
            key: Self.storageKey,
            data: try JSONEncoder().encode(saved.shuffled()),
            service: Self.storageKey,
            accessible: nil
        )

        let service = FavoritesPersistenceService(keychain: keychain)

        let kept = Set(inboundOnly(service).map(\.peerNoisePublicKey))
        #expect(kept == Set(((300 - Self.limit)..<300).map(noiseKey)))
        #expect(service.isFavorite(noiseKey(10_000)))
        #expect(service.isMutualFavorite(noiseKey(10_001)))

        // The saved copy is cut too, so the next launch and the next backup are small.
        let stored = try #require(keychain.load(key: Self.storageKey, service: Self.storageKey))
        #expect(try JSONDecoder().decode([Relationship].self, from: stored).count == Self.limit + 2)
    }

    /// What the device queued, while it was locked, before the user blocked.
    enum QueuedBefore: CaseIterable, Sendable {
        case nothing, noticeFromAnotherPeer, removedMutualFavorite
    }

    @Test(
        "A block from while the device was locked finds the Nostr key of a record over the bound",
        arguments: QueuedBefore.allCases
    )
    func blockWhileLockedFindsTheNostrKeyOfARecordOverTheBound(queuedBefore: QueuedBefore) throws {
        let npub = try NostrIdentity.generate().npub
        let blocked = noiseKey(0)
        let mutual = noiseKey(10_001)
        // Without anything queued the saved records are over the bound. Else
        // they fill it, and what is queued puts one more on top.
        let savedCount = queuedBefore == .nothing ? Self.limit + 1 : Self.limit
        var saved = (0..<savedCount).map {
            relationship(
                $0,
                isFavorite: false,
                theyFavoritedUs: true,
                updatedAt: 1_000 + TimeInterval($0),
                npub: $0 == 0 ? npub : nil
            )
        }
        saved.append(relationship(10_001, isFavorite: true, theyFavoritedUs: true, updatedAt: 2))
        let keychain = MockKeychain()
        keychain.save(
            key: Self.storageKey,
            data: try JSONEncoder().encode(saved),
            service: Self.storageKey,
            accessible: nil
        )
        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        var cleared: [Relationship] = []
        let subscription = service.deferredRelationshipCleared.sink { cleared.append($0) }
        defer { subscription.cancel() }

        switch queuedBefore {
        case .nothing:
            break
        case .noticeFromAnotherPeer:
            service.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey(9_000), favorited: true, peerNickname: "anon")
        case .removedMutualFavorite:
            service.removeFavorite(peerNoisePublicKey: mutual)
        }
        service.clearFavoriteRelationship(peerNoisePublicKey: blocked)
        keychain.simulatedGenericReadError = nil
        service.retryDeferredLoad()

        #expect(cleared.map(\.peerNoisePublicKey) == [blocked])
        #expect(cleared.first?.peerNostrPublicKey == npub)
        #expect(service.getFavoriteStatus(for: blocked) == nil)
        // The bound took no other record, as the block had made the room.
        #expect(inboundOnly(service).count == Self.limit)
        #expect(service.getFavoriteStatus(for: noiseKey(1)) != nil)
        let stored = try #require(keychain.load(key: Self.storageKey, service: Self.storageKey))
        #expect(try JSONDecoder().decode([Relationship].self, from: stored).count == service.favorites.count)
    }

    @Test("Records that an earlier build saved are cut to the bound also when the device was locked at launch")
    func savedRecordsAreCutToTheBoundAfterTheUnlock() throws {
        let keychain = MockKeychain()
        let saved = (0..<(Self.limit + 10)).map {
            relationship($0, isFavorite: false, theyFavoritedUs: true, updatedAt: 1_000 + TimeInterval($0))
        }
        keychain.save(
            key: Self.storageKey,
            data: try JSONEncoder().encode(saved),
            service: Self.storageKey,
            accessible: nil
        )
        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        #expect(service.favorites.isEmpty)
        keychain.simulatedGenericReadError = nil
        service.retryDeferredLoad()

        #expect(Set(inboundOnly(service).map(\.peerNoisePublicKey)) == Set((10..<(Self.limit + 10)).map(noiseKey)))
        let stored = try #require(keychain.load(key: Self.storageKey, service: Self.storageKey))
        #expect(try JSONDecoder().decode([Relationship].self, from: stored).count == Self.limit)
    }

    @Test("Restoring a backup keeps the bound")
    func restoredRecordsAreBounded() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        var backup = (0..<200).map {
            relationship($0, isFavorite: false, theyFavoritedUs: true, updatedAt: 1_000 + TimeInterval($0))
        }
        backup.append(relationship(10_000, isFavorite: true, theyFavoritedUs: false, updatedAt: 1))

        service.importBackupRelationships(backup)

        #expect(inboundOnly(service).count == Self.limit)
        #expect(service.isFavorite(noiseKey(10_000)))
    }

    @Test("Removing a favorite that favorited the user keeps the bound")
    func removingAMutualFavoriteKeepsTheBound() {
        let service = FavoritesPersistenceService(keychain: MockKeychain())
        let mutual = noiseKey(10_001)
        service.establishMutualFavorite(peerNoisePublicKey: mutual, peerNostrPublicKey: nil, peerNickname: "mutual")
        for index in 0..<Self.limit {
            service.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey(index), favorited: true, peerNickname: "anon")
        }

        service.removeFavorite(peerNoisePublicKey: mutual)

        #expect(inboundOnly(service).count == Self.limit)
        #expect(service.getFavoriteStatus(for: mutual)?.theyFavoritedUs == true)
    }
}
