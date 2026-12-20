//
// ChatMessageFormatterTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import SwiftUI
import Testing
@testable import bitchat

/// Counts full roster scans: `GeohashParticipantTracker.getVisiblePeople()`
/// asks its context whether each participant is blocked exactly once.
@MainActor
private final class RosterScanCountingContext: GeohashParticipantContext {
    private weak var base: ChatViewModel?
    private(set) var isBlockedCalls = 0

    init(base: ChatViewModel) {
        self.base = base
    }

    func displayNameForPubkey(_ pubkeyHex: String) -> String {
        base?.displayNameForPubkey(pubkeyHex) ?? "anon#\(pubkeyHex.suffix(4))"
    }

    func isBlocked(_ pubkeyHexLowercased: String) -> Bool {
        isBlockedCalls += 1
        return base?.isBlocked(pubkeyHexLowercased) ?? false
    }
}

@MainActor
struct ChatMessageFormatterTests {
    private let geohash = "u4pruyd"

    @Test func publicActionsKeepMeshAttributionAndDestinationWhileViewingGeochat() throws {
        let viewModel = makeViewModel()
        viewModel.activeChannel = .location(GeohashChannel(level: .city, geohash: geohash))
        viewModel.currentGeohash = geohash
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let peerID = PeerID(str: "0123456789abcdef")
        let actions = [
            ("* 🫂 bob hugs alice *", "🫂 hugs alice"),
            ("* bob gives alice a warm hug 🫂 *", "gives alice a warm hug 🫂"),
            ("* bob slaps alice around a bit with a large trout 🐟 *", "slaps alice around a bit with a large trout 🐟")
        ]

        for (wireText, actionBody) in actions {
            let incoming = BitchatMessage(
                sender: "bob",
                content: wireText,
                timestamp: Date(),
                isRelay: false,
                senderPeerID: peerID
            )
            #expect(viewModel.handlePublicMessage(incoming))
            let stored = try #require(viewModel.conversations.conversationsByID[.mesh]?.messages.first { $0.id == incoming.id })
            #expect(stored == incoming)
            #expect(viewModel.conversations.conversationsByID[.geohash(geohash)]?.messages.isEmpty ?? true)
            let body = formatter.formatMessageBody(stored, colorScheme: .dark)
            #expect(String(body.characters) == actionBody)
            let text = formatter.formatMessageAsText(stored, colorScheme: .dark)
            #expect(String(text.characters).hasPrefix("<@bob> \(actionBody)"))
        }
    }

    /// One people-sheet render asks for a color per row. Each lookup used to
    /// rebuild the palette from a fresh roster scan, making the sheet O(N²):
    /// 60 rows cost 3,600 block checks before a single row was laid out.
    @Test func geohashColorLookupsDoNotRescanTheRoster() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let pubkeys = await seedParticipants(60, in: viewModel)
        let counter = RosterScanCountingContext(base: viewModel)
        viewModel.participantTracker.configure(context: counter)
        defer { viewModel.participantTracker.configure(context: viewModel) }

        let first = pubkeys.map { viewModel.colorForNostrPubkey($0, isDark: true) }
        let second = pubkeys.map { viewModel.colorForNostrPubkey($0, isDark: true) }

        #expect(counter.isBlockedCalls == 0)
        #expect(first == second)
    }

    /// The palette follows roster membership: a newcomer gets a palette slot
    /// (not the hash fallback) and people already on screen keep theirs.
    @Test func paletteTracksMembershipChangesWithoutRecoloringExistingRows() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let pubkeys = await seedParticipants(10, in: viewModel)
        let before = pubkeys.map { viewModel.colorForNostrPubkey($0, isDark: true) }

        let newcomer = String(format: "%064x", 0xfeed)
        viewModel.participantTracker.recordParticipant(pubkeyHex: newcomer, geohash: geohash)
        await viewModel.participantTracker.pendingRefreshTask?.value

        // Palette colors use the configured saturation, which the hash
        // fallback can never produce exactly, so inequality proves a slot.
        #expect(viewModel.colorForNostrPubkey(newcomer, isDark: true) != Color(peerSeed: "nostr:" + newcomer, isDark: true))
        #expect(pubkeys.map { viewModel.colorForNostrPubkey($0, isDark: true) } == before)
    }

    @Test func formatMessageBodyAndHeaderHandleMentionsHashtagsURLsAndSystemMessages() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        viewModel.nickname = "jack"
        let formatter = ChatMessageFormatter(viewModel: viewModel)

        let peerID = PeerID(str: "0123456789abcdef")
        let geoHex = String(repeating: "a", count: 64)
        let geoPeerID = PeerID(nostr_: geoHex)
        viewModel.registerNostrKeyMapping(geoHex, for: geoPeerID)

        // Message containing a mention with hash suffix (@alice#1234 must NOT become a hashtag),
        // a standalone geohash hashtag (#u4pru), a URL, and a self-mention (@jack).
        let rich = BitchatMessage(
            id: "fmt-rich-1",
            sender: "alice#1234",
            content: "hey @jack and @alice#1234 meet at #u4pru see https://bitchat.free/docs",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: peerID,
            mentions: ["jack"]
        )

        for scheme: ColorScheme in [.dark, .light] {
            for theme in AppTheme.allCases {
                let body = formatter.formatMessageBody(rich, colorScheme: scheme, theme: theme)
                #expect(String(body.characters).contains("https://bitchat.free/docs"))
                // Second call hits the per-message cache cleanly.
                let cachedBody = formatter.formatMessageBody(rich, colorScheme: scheme, theme: theme)
                #expect(cachedBody == body)

                let header = formatter.formatMessageHeader(rich, colorScheme: scheme, theme: theme)
                #expect(String(header.characters).contains("alice#1234"))
                let modernName = formatter.formatModernSenderName(rich, colorScheme: scheme, theme: theme)
                #expect(String(modernName.characters).contains("alice"))
            }
        }

        // System message renders plain "system" header without angle brackets.
        let sysMsg = BitchatMessage(
            id: "fmt-sys-1",
            sender: "system",
            content: "joined #u4pru",
            timestamp: Date(),
            isRelay: false
        )
        let sysHeader = formatter.formatMessageHeader(sysMsg, colorScheme: .dark, theme: .matrix)
        #expect(String(sysHeader.characters) == "system")

        // Self message detection by senderPeerID and nickname#suffix.
        let selfByNick = BitchatMessage(
            id: "fmt-self-1",
            sender: "jack#9999",
            content: "hi",
            timestamp: Date(),
            isRelay: false
        )
        #expect(formatter.isSelfMessage(selfByNick))
        #expect(!formatter.isSelfMessage(rich))

        // colorForPeer routes geo peers to Nostr palette and mesh peers to mesh palette.
        let meshColor = formatter.colorForPeer(id: peerID, isDark: true)
        let geoColor = formatter.colorForPeer(id: geoPeerID, isDark: true)
        #expect(meshColor == formatter.colorForMeshPeer(id: peerID, isDark: true))
        #expect(geoColor == formatter.colorForNostrPubkey(String(repeating: "a", count: 64), isDark: true))

        // colorForSenderName matches self, geohash participants, and unknown fallback.
        #expect(formatter.colorForSenderName("jack", isDark: true) == PeerColorContrast.selfColor(isDark: true))
        let pubkeys = await seedParticipants(3, in: viewModel)
        viewModel.locationPresenceStore.setNickname("GeoAlice", for: pubkeys[0])
        viewModel.participantTracker.noteDisplayNameChanged(pubkeyHex: pubkeys[0])
        _ = formatter.colorForSenderName("GeoAlice", isDark: true)
        let unknownColor = formatter.colorForSenderName("TotallyUnknownPeer", isDark: false)
        #expect(unknownColor == Color(peerSeed: "totallyunknownpeer", isDark: false))
    }

    @Test func selfMentionHighlightingMatchesCaseInsensitiveUnicodeAndSuffixedTokens() throws {
        let transport = MockTransport()
        transport.myPeerID = PeerID(str: "ab12cd34ef560123")
        let viewModel = makeViewModel(transport: transport)
        viewModel.nickname = "caf\u{00E9}"
        // View geochat while formatting mesh messages to verify suffix resolution
        // follows the message's own transport rather than activeChannel.
        viewModel.activeChannel = .location(GeohashChannel(level: .city, geohash: geohash))
        let formatter = ChatMessageFormatter(viewModel: viewModel)

        let senderPeerID = PeerID(str: "0123456789abcdef")
        let myMeshSuffix = String(viewModel.meshService.myPeerID.id.prefix(4))
        let otherSuffix = myMeshSuffix.lowercased() == "ffff" ? "fffe" : "ffff"
        let selfColorDark = PeerColorContrast.selfColor(isDark: true)

        // 1. Uppercase decomposed @CAFE\u{0301} highlights inline as self and bolds body text.
        let upperDecomposedToken = "CAFE\u{0301}"
        let caseMsg = BitchatMessage(
            id: "fmt-self-case",
            sender: "bob",
            content: "ping @\(upperDecomposedToken) now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID,
            mentions: [upperDecomposedToken]
        )
        let unmentionedMsg = BitchatMessage(
            id: "fmt-unmentioned",
            sender: "bob",
            content: "ping @stranger now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID,
            mentions: nil
        )

        let matrixCase = formatter.formatMessageAsText(caseMsg, colorScheme: .dark, theme: .matrix)
        let matrixPlain = formatter.formatMessageAsText(unmentionedMsg, colorScheme: .dark, theme: .matrix)
        #expect(runColor(forSubstring: "CAFE\u{0301}", in: matrixCase) == selfColorDark)
        #expect(runFont(forExactText: " now", in: matrixCase) != runFont(forExactText: " now", in: matrixPlain))

        let bodyCase = formatter.formatMessageBody(caseMsg, colorScheme: .dark, theme: .liquidGlass)
        let bodyPlain = formatter.formatMessageBody(unmentionedMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@CAFE\u{0301}", in: bodyCase) == selfColorDark)
        #expect(runFont(forExactText: " now", in: bodyCase) != runFont(forExactText: " now", in: bodyPlain))

        // 2. Suffixed self-mention (@café#<MY_MESH_SUFFIX> with uppercase hex) highlights inline and bolds body text.
        let mySuffixedToken = "caf\u{00E9}#\(myMeshSuffix.uppercased())"
        let mySuffixedMsg = BitchatMessage(
            id: "fmt-self-suffixed",
            sender: "bob",
            content: "ping @\(mySuffixedToken) now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID,
            mentions: [mySuffixedToken]
        )
        let matrixSuffixed = formatter.formatMessageAsText(mySuffixedMsg, colorScheme: .dark, theme: .matrix)
        #expect(runColor(forSubstring: "caf\u{00E9}", in: matrixSuffixed) == selfColorDark)
        #expect(runFont(forExactText: " now", in: matrixSuffixed) != runFont(forExactText: " now", in: matrixPlain))

        let bodySuffixed = formatter.formatMessageBody(mySuffixedMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@caf\u{00E9}", in: bodySuffixed) == selfColorDark)
        #expect(runFont(forExactText: " now", in: bodySuffixed) != runFont(forExactText: " now", in: bodyPlain))

        // 3. Another peer sharing the same base nickname (@café#<otherSuffix>) must NOT highlight as self.
        let otherSuffixedToken = "caf\u{00E9}#\(otherSuffix)"
        let otherSuffixedMsg = BitchatMessage(
            id: "fmt-other-suffixed",
            sender: "bob",
            content: "ping @\(otherSuffixedToken) now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID,
            mentions: [otherSuffixedToken]
        )
        let matrixOther = formatter.formatMessageAsText(otherSuffixedMsg, colorScheme: .dark, theme: .matrix)
        #expect(runColor(forSubstring: "caf\u{00E9}", in: matrixOther) != selfColorDark)
        #expect(runFont(forExactText: " now", in: matrixOther) == runFont(forExactText: " now", in: matrixPlain))

        let bodyOther = formatter.formatMessageBody(otherSuffixedMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@caf\u{00E9}", in: bodyOther) != selfColorDark)
        #expect(runFont(forExactText: " now", in: bodyOther) == runFont(forExactText: " now", in: bodyPlain))

        // 4. Geohash message cached while viewing `.mesh` (no active geohash) invalidates
        // and highlights once `.location(geohash)` becomes active.
        let geoIdentity = try #require(viewModel.geohashIdentity(for: geohash))
        let myGeoSuffix = String(geoIdentity.publicKeyHex.suffix(4))
        let geoSender = PeerID(nostr: String(repeating: "b", count: 64))
        let geoToken = "CAFE\u{0301}#\(myGeoSuffix.uppercased())"
        let geoMsg = BitchatMessage(
            id: "fmt-geo-self-suffixed",
            sender: "bob#bbbb",
            content: "ping @\(geoToken) now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: geoSender,
            mentions: [geoToken]
        )
        viewModel.activeChannel = .mesh
        viewModel.currentGeohash = nil
        let bodyGeoBefore = formatter.formatMessageBody(geoMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@CAFE\u{0301}", in: bodyGeoBefore) != selfColorDark)

        viewModel.activeChannel = .location(GeohashChannel(level: .city, geohash: geohash))
        viewModel.currentGeohash = geohash
        let bodyGeoAfter = formatter.formatMessageBody(geoMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@CAFE\u{0301}", in: bodyGeoAfter) == selfColorDark)
        #expect(runFont(forExactText: " now", in: bodyGeoAfter) != runFont(forExactText: " now", in: bodyPlain))

        // 5. Mesh nickname collision: when another mesh peer has `café#<otherSuffix>`,
        // bare `@café` stops highlighting as self (matching `checkForMentions`), including on cached rows.
        let bareMeshMsg = BitchatMessage(
            id: "fmt-bare-collision",
            sender: "bob",
            content: "ping @caf\u{00E9} now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID,
            mentions: ["caf\u{00E9}"]
        )
        let bareNoCollision = formatter.formatMessageBody(bareMeshMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@caf\u{00E9}", in: bareNoCollision) == selfColorDark)

        let collisionID = PeerID(str: "9999000011112222")
        transport.peerNicknames = PeerDisplayNameResolver.resolve([(collisionID, "CAFÉ", true)], selfNickname: "café")
        #expect(transport.peerNicknames[collisionID] == "CAFÉ#9999")
        viewModel.allPeers = [BitchatPeer(peerID: collisionID, noisePublicKey: Data(), nickname: "CAFÉ#9999", isConnected: true, isReachable: true)]
        let bareWithCollision = formatter.formatMessageBody(bareMeshMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@caf\u{00E9}", in: bareWithCollision) != selfColorDark)
        #expect(runFont(forExactText: " now", in: bareWithCollision) == runFont(forExactText: " now", in: bodyPlain))
        let meshNameReads = transport.peerNicknameReadCount
        _ = formatter.formatMessageBody(bareMeshMsg, colorScheme: .dark, theme: .liquidGlass)
        _ = formatter.formatMessageAsText(bareMeshMsg, colorScheme: .dark, theme: .matrix)
        #expect(transport.peerNicknameReadCount == meshNameReads)
        transport.peerNicknames.removeAll()
        viewModel.allPeers = []

        // 6. Own nickname containing `#` + 4 hex characters (`dev#dead`) matches `@DEV#DEAD` as self.
        viewModel.nickname = "dev#dead"
        let hashNickMsg = BitchatMessage(
            id: "fmt-hash-own-nick",
            sender: "bob",
            content: "ping @DEV#DEAD now",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID,
            mentions: ["DEV#DEAD"]
        )
        let bodyHashNick = formatter.formatMessageBody(hashNickMsg, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@DEV", in: bodyHashNick) == selfColorDark)
        #expect(runFont(forExactText: " now", in: bodyHashNick) != runFont(forExactText: " now", in: bodyPlain))

        transport.peerNicknames[collisionID] = "dev#dead#9999"
        viewModel.allPeers = [BitchatPeer(peerID: collisionID, noisePublicKey: Data(), nickname: "dev#dead#9999", isConnected: true, isReachable: true)]
        let localToken = "dev#dead#\(myMeshSuffix)"
        let doubled = BitchatMessage(
            id: "fmt-hash-collision", sender: "bob", content: "ping @\(localToken) now",
            timestamp: Date(), isRelay: false, senderPeerID: senderPeerID, mentions: [localToken]
        )
        #expect(ChatComposerCoordinator(context: viewModel).parseMentions(from: doubled.content) == [localToken])
        #expect(AutocompleteService.mentionPrefix(in: "@dev#dead#12", cursorPosition: 12) == "dev#dead#12")
        let doubledBody = formatter.formatMessageBody(doubled, colorScheme: .dark, theme: .liquidGlass)
        #expect(runColor(forSubstring: "@dev", in: doubledBody) == selfColorDark)
    }

    /// The payment chip stands in for a Cashu token, so no part of the token
    /// may stay in the text. A token ending in `-` used to leave the `-`.
    @Test func cashuTokenEndingInDashLeavesNothingInTheText() {
        let viewModel = makeViewModel()
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let token = "cashuB" + String(repeating: "x", count: 46) + "-"
        let message = BitchatMessage(sender: "alice", content: "pay \(token) now", timestamp: Date(), isRelay: false)

        let body = formatter.formatMessageBody(message, colorScheme: .dark)
        #expect(String(body.characters) == "pay   now")
        let text = formatter.formatMessageAsText(message, colorScheme: .dark)
        #expect(String(text.characters).contains("pay   now"))
    }

    /// The message list drops a tap on a link with no scheme, so a link typed
    /// as `www.example.com` must carry `https://` to open.
    @Test func linksWithoutSchemeOpenOverHTTPSInBothFormats() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let message = BitchatMessage(
            id: "fmt-link-scheme-1",
            sender: "alice",
            content: "see www.example.com and http://example.org",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "0123456789abcdef")
        )

        let body = formatter.formatMessageBody(message, colorScheme: .dark)
        let text = formatter.formatMessageAsText(message, colorScheme: .dark)
        for formatted in [body, text] {
            // The text format also links the sender name (`bitchat://user/…`).
            let links = formatted.runs
                .compactMap { $0[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                .filter { $0.scheme != "bitchat" }
            #expect(links.map(\.absoluteString) == ["https://www.example.com", "http://example.org"])
            #expect(links.allSatisfy(MessageListExternalURLPolicy.isAllowed))
        }
    }

    @Test func formatMessageBodyLinkifiesCapitalizedWwwURLs() throws {
        let viewModel = makeViewModel()
        viewModel.nickname = "alice"
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let senderPeerID = PeerID(str: "0123456789abcdef")
        let palette = AppTheme.liquidGlass.palette(for: .dark)

        let linkCases: [(id: String, content: String, urlText: String)] = [
            ("fmt-www-1", "Www.example.com", "Www.example.com"),
            ("fmt-www-2", "WWW.EXAMPLE.COM", "WWW.EXAMPLE.COM"),
            ("fmt-www-3", "Visit WwW.example.com/docs today", "WwW.example.com/docs")
        ]

        for testCase in linkCases {
            let message = BitchatMessage(
                id: testCase.id,
                sender: "bob",
                content: testCase.content,
                timestamp: Date(),
                isRelay: false,
                senderPeerID: senderPeerID
            )
            let body = formatter.formatMessageBody(message, colorScheme: .dark, theme: .liquidGlass)
            #expect(String(body.characters) == testCase.content)

            let linkRuns = body.runs.filter { run in
                run.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] != nil
            }
            #expect(linkRuns.count == 1)
            let linkRun = try #require(linkRuns.first)
            #expect(String(body[linkRun.range].characters) == testCase.urlText)
            let linkURL = try #require(linkRun.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self])
            #expect(linkURL.absoluteString.lowercased().contains(testCase.urlText.lowercased()))
            #expect(linkRun.attributes[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] == .single)
            #expect(linkRun.attributes[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] == palette.accentBlue)

            for run in body.runs where run.range != linkRun.range {
                #expect(run.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] == nil)
                #expect(run.attributes[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] == nil)
            }
        }

        let plainHTTP = BitchatMessage(
            id: "fmt-www-plain",
            sender: "bob",
            content: "HTTP 404 on example.com",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: senderPeerID
        )
        let plainBody = formatter.formatMessageBody(plainHTTP, colorScheme: .dark, theme: .liquidGlass)
        #expect(String(plainBody.characters) == plainHTTP.content)
        #expect(plainBody.runs.allSatisfy {
            $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] == nil
                && $0.attributes[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] == nil
        })
    }

    // MARK: - Helpers

    private func makeViewModel(transport: MockTransport = MockTransport()) -> ChatViewModel {
        let keychain = MockKeychain()
        // A private location manager: the shared one is switched by other
        // suites running in parallel, and a switch resets the roster.
        let locationSuite = "ChatMessageFormatterTests.\(UUID().uuidString)"
        let locationStorage = UserDefaults(suiteName: locationSuite) ?? .standard
        locationStorage.removePersistentDomain(forName: locationSuite)
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            locationManager: LocationChannelManager(storage: locationStorage),
            userDefaults: locationStorage,
            panicMediaWipe: {}
        )
    }

    private func seedParticipants(_ count: Int, in viewModel: ChatViewModel) async -> [String] {
        let tracker = viewModel.participantTracker
        tracker.setActiveGeohash(geohash)
        let pubkeys = (1...count).map { String(format: "%064x", $0) }
        for pubkey in pubkeys {
            tracker.recordParticipant(pubkeyHex: pubkey, geohash: geohash)
        }
        await tracker.pendingRefreshTask?.value
        #expect(tracker.visiblePeople.count == count)
        return pubkeys
    }

    private func runColor(forSubstring needle: String, in text: AttributedString) -> Color? {
        for run in text.runs where String(text[run.range].characters).contains(needle) {
            return run.attributes[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self]
        }
        return nil
    }

    private func runFont(forExactText target: String, in text: AttributedString) -> Font? {
        for run in text.runs where String(text[run.range].characters) == target {
            return run.attributes[AttributeScopes.SwiftUIAttributes.FontAttribute.self]
        }
        return nil
    }
}
