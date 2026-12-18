//
// ContentModerationStoreTests.swift
// bitchatTests
//
// Unit tests for local content moderation (Guideline 1.2 report/hide +
// offline mesh board author blocking), Stealth/RAM-only enforcement,
// bounded FIFO eviction, panic-wipe erasure, and PlaceFeedOrganizer filtering.
//

import Foundation
import Testing
@testable import bitchat

@Suite("ContentModerationStore")
@MainActor
struct ContentModerationStoreTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "bitchat.tests.ContentModerationStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeBoardNotice(
        postIDByte: UInt8,
        authorKeyByte: UInt8,
        content: String
    ) -> NoticeItem {
        let post = BoardPostPacket(
            postID: Data(repeating: postIDByte, count: 16),
            geohash: "9q8yy",
            content: content,
            authorSigningKey: Data(repeating: authorKeyByte, count: 32),
            authorNickname: "mesh-user",
            createdAt: 1_700_000_000_000,
            expiresAt: 1_700_100_000_000,
            flags: 0,
            signature: Data(repeating: 0x01, count: 64)
        )
        return NoticeItem(post: post)
    }

    @Test
    func reportAndHidePersistsInEverydayModeAndFiltersPlaceFeed() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notificationCenter = NotificationCenter()

        let store = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        let firstNotice = makeBoardNotice(postIDByte: 0xAA, authorKeyByte: 0x11, content: "keep me")
        let secondNotice = makeBoardNotice(postIDByte: 0xBB, authorKeyByte: 0x22, content: "spam post")

        store.reportAndHideContent(id: secondNotice.id, reason: .spam)

        #expect(store.isContentHidden(secondNotice.id))
        #expect(!store.isContentHidden(firstNotice.id))
        #expect(store.revision == 1)

        let organized = PlaceFeedOrganizer.organize(
            items: [firstNotice, secondNotice],
            sort: .latest,
            filter: .all,
            blockedBoardAuthorKeys: store.blockedBoardAuthorKeys,
            hiddenItemIDs: store.reportedContentIDs
        )
        #expect(organized.map(\.id) == [firstNotice.id])

        // Re-hydrating in Everyday Mode restores persisted hidden items.
        let reloaded = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        #expect(reloaded.isContentHidden(secondNotice.id))
    }

    @Test
    func blockBoardAuthorNormalizesCaseAndFiltersOfflineBoardPosts() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notificationCenter = NotificationCenter()

        let store = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        let allowedNotice = makeBoardNotice(postIDByte: 0x01, authorKeyByte: 0x10, content: "hello")
        let blockedNotice = makeBoardNotice(postIDByte: 0x02, authorKeyByte: 0xAB, content: "abusive")
        let uppercaseAuthorKey = Data(repeating: 0xAB, count: 32).hexEncodedString().uppercased()

        store.blockBoardAuthor(signingKeyHex: "  \(uppercaseAuthorKey)  ")

        #expect(store.isBoardAuthorBlocked(uppercaseAuthorKey))
        #expect(store.isBoardAuthorBlocked(uppercaseAuthorKey.lowercased()))

        let organized = PlaceFeedOrganizer.organize(
            items: [allowedNotice, blockedNotice],
            sort: .latest,
            filter: .all,
            blockedBoardAuthorKeys: store.blockedBoardAuthorKeys,
            hiddenItemIDs: store.reportedContentIDs
        )
        #expect(organized.map(\.id) == [allowedNotice.id])
    }

    @Test
    func stealthAndRamOnlyModesDoNotPersistAndClearExistingDiskEntries() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notificationCenter = NotificationCenter()

        let store = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        store.reportAndHideContent(id: "post-1", reason: .abuse)
        store.blockBoardAuthor(signingKeyHex: "deadbeef")

        #expect(defaults.stringArray(forKey: ContentModerationStore.reportedContentDefaultsKey) == ["post-1"])
        #expect(defaults.stringArray(forKey: ContentModerationStore.blockedBoardAuthorsDefaultsKey) == ["deadbeef"])

        // Switching to Stealth Mode removes disk persistence while keeping active session protections.
        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        store.clearPersistedData()

        #expect(defaults.object(forKey: ContentModerationStore.reportedContentDefaultsKey) == nil)
        #expect(defaults.object(forKey: ContentModerationStore.blockedBoardAuthorsDefaultsKey) == nil)
        #expect(store.isContentHidden("post-1"))
        #expect(store.isBoardAuthorBlocked("deadbeef"))

        // New hides/blocks while in Stealth Mode stay in RAM only.
        store.reportAndHideContent(id: "post-2", reason: .illegal)
        store.blockBoardAuthor(signingKeyHex: "cafebabe")
        #expect(store.isContentHidden("post-2"))
        #expect(store.isBoardAuthorBlocked("cafebabe"))
        #expect(defaults.object(forKey: ContentModerationStore.reportedContentDefaultsKey) == nil)
        #expect(defaults.object(forKey: ContentModerationStore.blockedBoardAuthorsDefaultsKey) == nil)

        // Fresh launch under Stealth Mode starts clean.
        let freshStealthStore = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        #expect(freshStealthStore.reportedContentIDs.isEmpty)
        #expect(freshStealthStore.blockedBoardAuthorKeys.isEmpty)
    }

    @Test
    func resetForPanicSynchronouslyErasesMemoryAndDisk() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notificationCenter = NotificationCenter()

        let store = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        store.reportAndHideContent(id: "post-panic", reason: .illegal)
        store.blockBoardAuthor(signingKeyHex: "feedface")

        store.resetForPanic()

        #expect(store.reportedContentIDs.isEmpty)
        #expect(store.blockedBoardAuthorKeys.isEmpty)
        #expect(defaults.object(forKey: ContentModerationStore.reportedContentDefaultsKey) == nil)
        #expect(defaults.object(forKey: ContentModerationStore.blockedBoardAuthorsDefaultsKey) == nil)
    }

    @Test
    func enforcesBoundedFIFOCaps() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let notificationCenter = NotificationCenter()

        let store = ContentModerationStore(defaults: defaults, notificationCenter: notificationCenter)
        for index in 0..<(ContentModerationStore.maxReportedContentIDs + 5) {
            store.reportAndHideContent(id: "item-\(index)", reason: .spam)
        }
        #expect(store.reportedContentIDs.count == ContentModerationStore.maxReportedContentIDs)
        #expect(!store.isContentHidden("item-0"))
        #expect(store.isContentHidden("item-\(ContentModerationStore.maxReportedContentIDs + 4)"))

        for index in 0..<(ContentModerationStore.maxBlockedBoardAuthors + 3) {
            store.blockBoardAuthor(signingKeyHex: String(format: "%064x", index))
        }
        #expect(store.blockedBoardAuthorKeys.count == ContentModerationStore.maxBlockedBoardAuthors)
        #expect(!store.isBoardAuthorBlocked(String(format: "%064x", 0)))
        #expect(store.isBoardAuthorBlocked(String(format: "%064x", ContentModerationStore.maxBlockedBoardAuthors + 2)))
    }
}
