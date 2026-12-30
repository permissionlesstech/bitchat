//
// PostExpiryTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import XCTest
@testable import bitchat

final class PostExpiryTests: XCTestCase {
    private let legacyGeoKey = "bitchat.postExpiry.lastUsed"
    private let meshKey = "bitchat.postExpiry.lastUsedMesh"
    private var suiteName = ""
    private var isolatedDefaults: UserDefaults?

    private var defaults: UserDefaults {
        guard let isolatedDefaults else {
            preconditionFailure("PostExpiryTests.setUpWithError() must initialize isolatedDefaults before test execution")
        }
        return isolatedDefaults
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "PostExpiryTests.\(UUID().uuidString)"
        isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        if !suiteName.isEmpty {
            isolatedDefaults?.removePersistentDomain(forName: suiteName)
        }
        isolatedDefaults = nil
        suiteName = ""
        try super.tearDownWithError()
    }

    func test_optionsOrderAndDurations() {
        XCTAssertEqual(
            PostExpiry.options(allowsPermanent: true),
            [.hours1, .hours6, .hours24, .days7, .permanent]
        )
        XCTAssertEqual(
            PostExpiry.options(allowsPermanent: false),
            [.hours1, .hours6, .hours24, .days7]
        )
        XCTAssertEqual(PostExpiry.hours1.duration, 3_600)
        XCTAssertEqual(PostExpiry.hours6.duration, 21_600)
        XCTAssertEqual(PostExpiry.hours24.duration, 86_400)
        XCTAssertEqual(PostExpiry.days7.duration, 604_800)
        XCTAssertNil(PostExpiry.permanent.duration)

        // All expiring options fit within the mesh board wire cap.
        let maxWireSeconds = TimeInterval(BoardWireConstants.maxLifetimeMs) / 1000
        for option in PostExpiry.expiringOptions {
            XCTAssertNotNil(option.duration)
            XCTAssertLessThanOrEqual(option.duration ?? 0, maxWireSeconds)
        }
    }

    func test_expirationDateCalculation() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        XCTAssertEqual(PostExpiry.hours1.expirationDate(from: base), base.addingTimeInterval(3_600))
        XCTAssertEqual(PostExpiry.hours6.expirationDate(from: base), base.addingTimeInterval(21_600))
        XCTAssertEqual(PostExpiry.hours24.expirationDate(from: base), base.addingTimeInterval(86_400))
        XCTAssertEqual(PostExpiry.days7.expirationDate(from: base), base.addingTimeInterval(604_800))
        XCTAssertNil(PostExpiry.permanent.expirationDate(from: base))
    }

    func test_lastUsedDefaultsToPermanentAndDays7ForMesh() {
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)
    }

    func test_geoChoiceIsNotSaved() {
        // A non-∞ geo post also goes to the mesh board under the device key,
        // so the geo composers never keep a non-∞ choice for later posts.
        for option in PostExpiry.allCases {
            PostExpiry.persistLastUsed(option, allowsPermanent: true, in: defaults)
            XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)
            XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)
        }
        XCTAssertNil(defaults.object(forKey: legacyGeoKey))
        XCTAssertNil(defaults.object(forKey: meshKey))
    }

    func test_legacyGeoChoiceIsIgnored() {
        // Earlier builds saved the geo choice here, and mesh fell back to it.
        defaults.set(PostExpiry.hours6.rawValue, forKey: legacyGeoKey)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)
    }

    func test_meshChoiceIsSaved() {
        PostExpiry.persistLastUsed(.hours1, allowsPermanent: false, in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .hours1)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)

        // ∞ is not a mesh option, so it never replaces the saved mesh choice.
        PostExpiry.persistLastUsed(.permanent, allowsPermanent: false, in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .hours1)
    }

    func test_meshIgnoresInvalidSavedValues() {
        defaults.set(PostExpiry.permanent.rawValue, forKey: meshKey)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)

        defaults.set("2h", forKey: meshKey)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)
    }

    func test_clearPersistedRemovesMeshAndLegacyKeys() {
        defaults.set(PostExpiry.hours6.rawValue, forKey: legacyGeoKey)
        PostExpiry.persistLastUsed(.hours1, allowsPermanent: false, in: defaults)

        PostExpiry.clearPersisted(in: defaults)

        XCTAssertNil(defaults.object(forKey: legacyGeoKey))
        XCTAssertNil(defaults.object(forKey: meshKey))
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)
    }

    @MainActor
    func test_boardManagerCreatePostSupportsSubDayLifetimesAndClampsUpperBound() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let store = BoardStore(persistsToDisk: false, now: { baseDate })
        let transport = MockTransport()
        let manager = BoardManager(
            transport: transport,
            store: store,
            now: { baseDate },
            publishToNostr: { _, _, _, _, _ in nil },
            deleteFromNostr: { _, _ in }
        )

        XCTAssertTrue(
            manager.createPost(
                content: "six hours",
                geohash: "9q8yy",
                urgent: false,
                lifetime: PostExpiry.hours6.duration!,
                nickname: "alice"
            )
        )
        let sixHourPayload = try XCTUnwrap(transport.sentBoardPayloads.last)
        guard case .post(let sixHourPost) = BoardWire.decode(from: sixHourPayload) else {
            XCTFail("Expected decodable 6h BoardPostPacket")
            return
        }
        XCTAssertEqual(sixHourPost.expiresAt - sixHourPost.createdAt, 6 * 60 * 60 * 1000)

        // Oversized lifetime is clamped to BoardWireConstants.maxLifetimeMs (7 days).
        XCTAssertTrue(
            manager.createPost(
                content: "clamped",
                geohash: "9q8yy",
                urgent: false,
                lifetime: 30 * 24 * 60 * 60,
                nickname: "alice"
            )
        )
        let clampedPayload = try XCTUnwrap(transport.sentBoardPayloads.last)
        guard case .post(let clampedPost) = BoardWire.decode(from: clampedPayload) else {
            XCTFail("Expected decodable clamped BoardPostPacket")
            return
        }
        XCTAssertEqual(clampedPost.expiresAt - clampedPost.createdAt, BoardWireConstants.maxLifetimeMs)
    }
}
