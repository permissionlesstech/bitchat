import Foundation
import Testing
@testable import bitchat

/// The Place and Following feeds read the same kind-1 tags. These pin the one
/// rule per tag that both feeds share.
struct NostrTextNoteTagsTests {
    private func parse(
        _ tags: [[String]],
        acceptsGeohash: (String) -> Bool = { _ in true }
    ) -> NostrProtocol.TextNoteTags {
        NostrProtocol.parseTextNoteTags(from: tags, acceptsGeohash: acceptsGeohash)
    }

    @Test func keepsTheFirstGeohashTheFeedAccepts() {
        let cells: Set<String> = ["u4pruydq", "u4pruydr"]
        let parsed = parse(
            [["g", "9q8yyk8y"], ["G", "U4PRUYDR"], ["g", "u4pruydq"]],
            acceptsGeohash: cells.contains
        )

        // Tag names and values are matched in lower case, and a later
        // accepted cell does not replace the first one.
        #expect(parsed.geohash == "u4pruydr")
    }

    @Test func hasNoGeohashWhenTheFeedAcceptsNone() {
        #expect(parse([["g", "9q8yyk8y"]], acceptsGeohash: { _ in false }).geohash == nil)
        #expect(parse([["g", ""], ["g", "u4pruydq"]], acceptsGeohash: { !$0.isEmpty }).geohash == "u4pruydq")
    }

    @Test func keepsTheFirstUsableNickname() {
        let parsed = parse([["n", "   "], ["n", " alice "], ["n", "bob"]])

        #expect(parsed.nickname == "alice")
    }

    @Test func truncatesAnOverlongNickname() {
        let parsed = parse([["n", String(repeating: "a", count: String.maxNicknameUTF8Bytes + 10)]])

        #expect(parsed.nickname?.utf8.count == String.maxNicknameUTF8Bytes)
    }

    @Test func keepsTheFirstExpirationThatParses() {
        let parsed = parse([["expiration", "soon"], ["expiration", "1700003600"], ["expiration", "1700000000"]])

        #expect(parsed.expiresAt == Date(timeIntervalSince1970: 1_700_003_600))
        #expect(parse([["expiration", "soon"]]).expiresAt == nil)
    }

    @Test func readsTeleportButNotUrgent() {
        #expect(parse([["t", "Teleport"]]).isTeleported)
        #expect(!parse([["t", "urgent"]]).isTeleported)
        // An untrusted note cannot mark itself urgent: the result has no such field.
        #expect(parse([["t", "urgent"]]) == NostrProtocol.TextNoteTags())
    }

    @Test func ignoresTagsWithoutAValue() {
        let parsed = parse([["g"], ["n"], ["expiration"], ["t"], []])

        #expect(parsed == NostrProtocol.TextNoteTags())
    }
}
