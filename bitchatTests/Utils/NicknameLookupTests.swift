import Testing
@testable import bitchat

/// `/block` prints `listedName`, and `/unblock` reads it back with
/// `uniquePeerIDString`. Each case checks both directions.
struct NicknameLookupTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let nickname: String
        let displayName: String
        let otherNickname: String
        let otherDisplayName: String
        let expected: String
    }

    @Test(arguments: [
        Case(
            testDescription: "nobody shares the name",
            nickname: "alice", displayName: "alice",
            otherNickname: "bob", otherDisplayName: "bob",
            expected: "alice"
        ),
        Case(
            testDescription: "both have the same nickname",
            nickname: "alice", displayName: "alice",
            otherNickname: "alice", otherDisplayName: "alice",
            expected: "alice#aaaa"
        ),
        Case(
            testDescription: "the petname equals the nickname of the other",
            nickname: "carol", displayName: "alice",
            otherNickname: "alice", otherDisplayName: "alice",
            expected: "alice#aaaa"
        ),
        Case(
            testDescription: "the other hides the same nickname behind a petname",
            nickname: "alice", displayName: "alice",
            otherNickname: "alice", otherDisplayName: "work",
            expected: "alice#aaaa"
        ),
        Case(
            testDescription: "only the hidden nickname is shared",
            nickname: "alice", displayName: "home",
            otherNickname: "alice", otherDisplayName: "alice",
            expected: "home"
        ),
        Case(
            testDescription: "the same name in NFC and NFD form",
            nickname: "jos\u{E9}", displayName: "jos\u{E9}",
            otherNickname: "jose\u{301}", otherDisplayName: "jose\u{301}",
            expected: "jos\u{E9}#aaaa"
        )
    ])
    func listedNameResolvesBackToTheSamePeer(_ testCase: Case) {
        let peer = (
            id: String(repeating: "a", count: 16),
            nickname: testCase.nickname,
            displayName: testCase.displayName
        )
        let other = (
            id: String(repeating: "b", count: 16),
            nickname: testCase.otherNickname,
            displayName: testCase.otherDisplayName
        )
        let peers = [peer, other]

        let name = NicknameLookup.listedName(for: peer, among: peers)

        #expect(name == testCase.expected)
        #expect(NicknameLookup.uniquePeerIDString(for: name, peers: peers) == peer.id)
    }
}
