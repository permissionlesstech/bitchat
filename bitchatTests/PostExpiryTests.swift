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
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "PostExpiryTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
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

    func test_lastUsedPersistsIndependentlyAndClears() {
        PostExpiry.persistLastUsed(.hours6, allowsPermanent: true, in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .hours6)
        // Before mesh has its own saved preference, it inherits an expiring general choice.
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .hours6)

        // Switching permanent-capable back to permanent falls mesh back to its default (7d).
        PostExpiry.persistLastUsed(.permanent, allowsPermanent: true, in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .days7)

        // Saving a mesh preference does not overwrite the permanent-capable preference.
        PostExpiry.persistLastUsed(.hours1, allowsPermanent: false, in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .hours1)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)

        // Ignoring permanent when asked to persist for mesh-only scope.
        PostExpiry.persistLastUsed(.permanent, allowsPermanent: false, in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: false, in: defaults), .hours1)

        // Clearing resets both back to defaults.
        PostExpiry.clearPersisted(in: defaults)
        XCTAssertEqual(PostExpiry.lastUsed(allowsPermanent: true, in: defaults), .permanent)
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
            return XCTFail("Expected decodable 6h BoardPostPacket")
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
            return XCTFail("Expected decodable clamped BoardPostPacket")
        }
        XCTAssertEqual(clampedPost.expiresAt - clampedPost.createdAt, BoardWireConstants.maxLifetimeMs)
    }
}
