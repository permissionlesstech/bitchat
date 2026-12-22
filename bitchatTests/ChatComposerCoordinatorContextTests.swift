//
// ChatComposerCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatComposerCoordinator` against a mock `ChatComposerContext` —
// proving the coordinator works without a `ChatViewModel`, following the
// `ChatDeliveryCoordinatorContextTests` exemplar.
//
// Scope note: mention parsing uses the shared, precompiled
// `ChatViewModel.Patterns.mention` regex (a static, stateless singleton);
// everything else flows through the mock context.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatComposerContext` proving that
/// `ChatComposerCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatComposerContext: ChatComposerContext {
    // Autocomplete UI state. Every write is counted: each one republishes the
    // composer state (and re-renders the message rows) in the real owner.
    var autocompleteSuggestions: [String] = [] { didSet { autocompleteStateWrites += 1 } }
    var autocompleteRange: NSRange? { didSet { autocompleteStateWrites += 1 } }
    var showAutocomplete = false { didSet { autocompleteStateWrites += 1 } }
    var selectedAutocompleteIndex = -1 { didSet { autocompleteStateWrites += 1 } }
    private(set) var autocompleteStateWrites = 0
    var queryResult: (suggestions: [String], range: NSRange?) = ([], nil)
    private(set) var queriedPeerCandidates: [[String]] = []
    private(set) var appliedSuggestions: [(suggestion: String, text: String, range: NSRange)] = []

    func autocompleteQuery(
        for text: String,
        peers: [String],
        cursorPosition: Int
    ) -> (suggestions: [String], range: NSRange?) {
        queriedPeerCandidates.append(peers.sorted())
        return queryResult
    }

    func applyAutocompleteSuggestion(_ suggestion: String, to text: String, range: NSRange) -> String {
        appliedSuggestions.append((suggestion, text, range))
        guard let textRange = Range(range, in: text) else { return text }
        return text.replacingCharacters(in: textRange, with: suggestion)
    }

    // Identity & channel state
    var nickname = "me"
    var myPeerID = PeerID(str: "0011223344556677")
    var activeChannel: ChannelID = .mesh
    var meshNickname = "me"
    var meshNicknamesByPeerID: [PeerID: String] = [:]
    var blockedMeshNicknames: Set<String> = []
    var blockedNostrPubkeys: Set<String> = []

    func meshPeerNicknames() -> [PeerID: String] { meshNicknamesByPeerID }

    func isMeshNicknameBlocked(_ nickname: String) -> Bool {
        blockedMeshNicknames.contains(nickname)
    }

    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeys.contains(pubkeyHexLowercased.lowercased())
    }

    // Geohash identity
    var geoNicknames: [String: String] = [:]
    static let dummyIdentity = NostrIdentity(
        privateKey: Data(repeating: 0x11, count: 32),
        publicKey: Data(repeating: 0x22, count: 32),
        npub: "npub1mock",
        createdAt: Date(timeIntervalSince1970: 0)
    )

    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        Self.dummyIdentity
    }
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatComposerCoordinator` against `MockChatComposerContext` with
/// no `ChatViewModel`.
struct ChatComposerCoordinatorContextTests {

    @Test @MainActor
    func updateAutocomplete_onMesh_excludesOwnNicknameAndPublishesSuggestions() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.meshNicknamesByPeerID = [
            PeerID(str: "1111111111111111"): "alice",
            PeerID(str: "2222222222222222"): "bob",
            PeerID(str: "3333333333333333"): "me"
        ]

        // Matching query: suggestions and range are published, index resets.
        context.queryResult = (["@alice"], NSRange(location: 0, length: 3))
        coordinator.updateAutocomplete(for: "@al", cursorPosition: 3)
        #expect(context.queriedPeerCandidates == [["alice", "bob"]])
        #expect(context.autocompleteSuggestions == ["@alice"])
        #expect(context.autocompleteRange == NSRange(location: 0, length: 3))
        #expect(context.showAutocomplete)
        #expect(context.selectedAutocompleteIndex == 0)

        // No match: all autocomplete state is cleared.
        context.queryResult = ([], nil)
        context.selectedAutocompleteIndex = 3
        coordinator.updateAutocomplete(for: "plain text", cursorPosition: 5)
        #expect(context.autocompleteSuggestions.isEmpty)
        #expect(context.autocompleteRange == nil)
        #expect(!context.showAutocomplete)
        #expect(context.selectedAutocompleteIndex == 0)
    }

    @Test @MainActor
    func updateAutocomplete_onLocationChannel_buildsGeoTokensWithoutOwnToken() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        context.geoNicknames = [
            "aaaabbbbccccdddd": "carol",
            // Own token (nickname#last-4-of-pubkey) must be removed; the dummy
            // identity's public key hex ends in "2222".
            "ffffeeeeddddcccc2222": "me"
        ]

        coordinator.updateAutocomplete(for: "@ca", cursorPosition: 3)
        #expect(context.queriedPeerCandidates == [["carol#dddd"]])
    }

    @Test @MainActor
    func updateAutocomplete_excludesBlockedMeshAndGeohashPeers() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.meshNicknamesByPeerID = [
            PeerID(str: "1111111111111111"): "alice",
            PeerID(str: "2222222222222222"): "eve",
            PeerID(str: "3333333333333333"): "me"
        ]
        context.blockedMeshNicknames = ["eve"]
        context.queryResult = (["@alice"], NSRange(location: 0, length: 3))

        coordinator.updateAutocomplete(for: "@a", cursorPosition: 2)
        #expect(context.queriedPeerCandidates == [["alice"]])

        let geoContext = MockChatComposerContext()
        let geoCoordinator = ChatComposerCoordinator(context: geoContext)
        geoContext.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        geoContext.geoNicknames = [
            "aaaabbbbccccdddd": "carol",
            "bbbbccccddddeeee": "blocked"
        ]
        geoContext.blockedNostrPubkeys = ["bbbbccccddddeeee"]

        geoCoordinator.updateAutocomplete(for: "@", cursorPosition: 1)
        #expect(geoContext.queriedPeerCandidates == [["carol#dddd"]])
    }

    @Test @MainActor
    func updateAutocomplete_withoutMentionTokenAtCursor_skipsCandidateQuery() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.meshNicknamesByPeerID = [PeerID(str: "1111111111111111"): "alice"]
        context.queryResult = (["@alice"], NSRange(location: 3, length: 3))

        // Plain text, and a mention that no longer ends at the cursor: the
        // query could not suggest anything, so it never runs.
        coordinator.updateAutocomplete(for: "plain text", cursorPosition: 10)
        coordinator.updateAutocomplete(for: "hi @al there", cursorPosition: 12)
        #expect(context.queriedPeerCandidates.isEmpty)
        #expect(context.autocompleteSuggestions.isEmpty)
        #expect(!context.showAutocomplete)

        // The same text with the cursor right after the token queries.
        coordinator.updateAutocomplete(for: "hi @al there", cursorPosition: 6)
        #expect(context.queriedPeerCandidates == [["alice"]])
        #expect(context.autocompleteSuggestions == ["@alice"])
        #expect(context.showAutocomplete)
    }

    @Test @MainActor
    func updateAutocomplete_rewritesNothingWhenStateIsUnchanged() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.meshNicknamesByPeerID = [PeerID(str: "1111111111111111"): "alice"]

        // The first clear only has to reset the highlight index.
        coordinator.updateAutocomplete(for: "hello", cursorPosition: 5)
        #expect(context.autocompleteStateWrites == 1)
        #expect(context.selectedAutocompleteIndex == 0)

        // Typing pauses in plain text then leave the state untouched.
        coordinator.updateAutocomplete(for: "hello there", cursorPosition: 11)
        #expect(context.autocompleteStateWrites == 1)

        // Showing suggestions writes; re-querying the same result does not.
        context.queryResult = (["@alice"], NSRange(location: 0, length: 2))
        coordinator.updateAutocomplete(for: "@a", cursorPosition: 2)
        let writesAfterShowing = context.autocompleteStateWrites
        #expect(writesAfterShowing == 4)
        coordinator.updateAutocomplete(for: "@a", cursorPosition: 2)
        #expect(context.autocompleteStateWrites == writesAfterShowing)

        // A moved highlight is still reset to the first suggestion.
        context.selectedAutocompleteIndex = 2
        coordinator.updateAutocomplete(for: "@a", cursorPosition: 2)
        #expect(context.selectedAutocompleteIndex == 0)
    }

    @Test @MainActor
    func completeNickname_appliesSuggestionResetsStateAndReturnsCursor() throws {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)

        // Without an active range the text is untouched.
        var text = "hello @al"
        #expect(coordinator.completeNickname("@alice", in: &text) == text.count)
        #expect(context.appliedSuggestions.isEmpty)

        // With a range the suggestion is applied and state cleared.
        text = "👋 hi @al and bob"
        let mentionRange = try #require(text.range(of: "@al"))
        context.autocompleteRange = NSRange(mentionRange, in: text)
        context.autocompleteSuggestions = ["@alice"]
        context.showAutocomplete = true
        let cursor = coordinator.completeNickname("@alice", in: &text)
        #expect(text == "👋 hi @alice and bob")
        #expect(cursor == "👋 hi @alice".count)
        #expect(!context.showAutocomplete)
        #expect(context.autocompleteSuggestions.isEmpty)
        #expect(context.autocompleteRange == nil)
        #expect(context.selectedAutocompleteIndex == 0)
    }

    @Test @MainActor
    func parseMentions_acceptsKnownPeersOwnNicknameAndHashSuffix() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.meshNicknamesByPeerID = [PeerID(str: "1111111111111111"): "alice"]

        let mentions = coordinator.parseMentions(
            from: "hi @alice and @me and @me#0011 but not @stranger"
        )
        #expect(Set(mentions) == ["alice", "me", "me#0011"])
    }

    @Test @MainActor
    func parseMentions_matchesUnicodeEquivalentNicknames() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        let precomposed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        let nonPrecomposable = "q\u{0301}"
        let indicNFC = "नमस्ते"
        context.meshNicknamesByPeerID = [
            PeerID(str: "1111111111111111"): precomposed,
            PeerID(str: "2222222222222222"): nonPrecomposable,
            PeerID(str: "3333333333333333"): indicNFC
        ]

        let mentions = coordinator.parseMentions(
            from: "hi @\(decomposed) and @\(nonPrecomposable) and @\(indicNFC)"
        )
        #expect(mentions.count == 3)
        #expect(Array(mentions[0].unicodeScalars) == Array(precomposed.unicodeScalars))
        #expect(Array(mentions[1].unicodeScalars) == Array(nonPrecomposable.unicodeScalars))
        #expect(Array(mentions[2].unicodeScalars) == Array(indicNFC.unicodeScalars))
    }

    @Test @MainActor
    func parseMentions_skipsOversizedCombiningMarkTokensAndRejectsLeadingBareMarks() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        let overlong = "a" + String(repeating: "\u{0300}", count: 600)
        let leadingMark = "\u{0301}alice"
        let leadingHalfwidthMark = "\u{FF9E}alice"
        context.geoNicknames[String(repeating: "aa", count: 32)] = overlong
        context.geoNicknames[String(repeating: "bb", count: 32)] = leadingMark
        context.geoNicknames[String(repeating: "cc", count: 32)] = leadingHalfwidthMark
        context.meshNicknamesByPeerID = [PeerID(str: "1111111111111111"): "alice"]

        let mentions = coordinator.parseMentions(
            from: "hi @\(overlong) @\(leadingMark) @\(leadingHalfwidthMark) @alice"
        )
        #expect(mentions == ["alice"])

        // Cap scanned mention matches at 64 so a flood of `@u0 @u1 ...` cannot
        // allocate unbounded candidates before `@alice` at position 80.
        let flood = (0..<80).map { "@u\($0)" }.joined(separator: " ") + " @alice"
        #expect(coordinator.parseMentions(from: flood).isEmpty)
    }

    @Test @MainActor
    func parseMentions_acceptsGeohashHashSuffixAndCaseInsensitiveMatches() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        let peerPubkey = String(repeating: "ab", count: 32)
        context.geoNicknames[peerPubkey] = "Bob"

        let mySuffix = String(MockChatComposerContext.dummyIdentity.publicKeyHex.suffix(4))
        let peerSuffix = String(peerPubkey.suffix(4))
        let mentions = coordinator.parseMentions(
            from: "ping @ME#\(mySuffix.uppercased()) and @bob#\(peerSuffix) and @stranger#ffff"
        )

        #expect(Set(mentions.map { $0.lowercased() }) == ["me#\(mySuffix)", "bob#\(peerSuffix)"])
    }

    @Test @MainActor
    func parseMentions_acceptsMaxLengthNostrNicknameWithGeohashSuffix() {
        let context = MockChatComposerContext()
        let coordinator = ChatComposerCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        // Inbound Nostr admits `"n"` tag values up to this many bytes, and
        // autocomplete appends a five-byte `#abcd` suffix on top of that.
        let maxNick = String(repeating: "a", count: TransportConfig.nostrMaxEventTagValueBytes)
        let overNick = String(repeating: "b", count: TransportConfig.nostrMaxEventTagValueBytes + 1)
        let maxPubkey = String(repeating: "cd", count: 32)
        let overPubkey = String(repeating: "ef", count: 32)
        context.geoNicknames[maxPubkey] = maxNick
        context.geoNicknames[overPubkey] = overNick

        let maxToken = "\(maxNick)#\(maxPubkey.suffix(4))"
        let overToken = "\(overNick)#\(overPubkey.suffix(4))"
        let mentions = coordinator.parseMentions(
            from: "hi @\(maxToken) and @\(maxNick) and @\(overToken) and @\(overNick)"
        )

        // The suffix does not count against the nickname ceiling, but a
        // nickname over the ceiling is still skipped with or without one.
        #expect(mentions == [maxToken, maxNick])
    }
}
