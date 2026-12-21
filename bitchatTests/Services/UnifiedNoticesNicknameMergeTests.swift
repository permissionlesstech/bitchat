import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct UnifiedNoticesNicknameMergeTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private var baseMs: UInt64 { UInt64(baseDate.timeIntervalSince1970 * 1000) }

    @Test func paddedNicknamesStillDedupeAgainstTrimmedNotes() {
        let post = BoardPostPacket(
            postID: Data(repeating: 0x11, count: 16),
            geohash: "9q8yyk",
            content: "hello",
            authorSigningKey: Data(repeating: 0x33, count: 32),
            authorNickname: "  alice  ",
            createdAt: baseMs,
            expiresAt: 0,
            flags: 0,
            signature: Data(repeating: 0x44, count: 64)
        )
        let note = LocationNotesManager.Note(
            id: String(repeating: "a", count: 64),
            pubkey: String(repeating: "b", count: 64),
            content: "hello",
            createdAt: baseDate,
            nickname: "alice",
            geohash: "9q8yyk"
        )
        let merged = UnifiedNotices.merge(posts: [post], notes: [note])
        #expect(merged.count == 1)
        #expect(merged[0].isBoardPost)
    }

    @Test func alreadyTrimmedNicknamesStillDedupe() {
        let post = BoardPostPacket(
            postID: Data(repeating: 0x11, count: 16),
            geohash: "9q8yyk",
            content: "hello",
            authorSigningKey: Data(repeating: 0x33, count: 32),
            authorNickname: "alice",
            createdAt: baseMs,
            expiresAt: 0,
            flags: 0,
            signature: Data(repeating: 0x44, count: 64)
        )
        let note = LocationNotesManager.Note(
            id: String(repeating: "a", count: 64),
            pubkey: String(repeating: "b", count: 64),
            content: "hello",
            createdAt: baseDate,
            nickname: "alice",
            geohash: "9q8yyk"
        )
        let merged = UnifiedNotices.merge(posts: [post], notes: [note])
        #expect(merged.count == 1)
    }
}
