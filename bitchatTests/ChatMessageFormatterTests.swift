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

    @Test func lightningURIsBolt11AndLnurlCollapseCleanlyWithoutDuplicateSpacing() {
        let viewModel = makeViewModel()
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let bolt11 = "lnbc1" + String(repeating: "q", count: 55)
        let lnurl = "lnurl1" + String(repeating: "p", count: 24)
        let uri = "lightning:\(bolt11)"
        let message = BitchatMessage(
            id: "fmt-ln-1",
            sender: "alice",
            content: "a \(uri) b \(bolt11) c \(lnurl) d",
            timestamp: Date(),
            isRelay: false
        )

        let body = formatter.formatMessageBody(message, colorScheme: .dark)
        #expect(String(body.characters) == "a   b   c   d")
        let text = formatter.formatMessageAsText(message, colorScheme: .dark)
        #expect(String(text.characters).contains("a   b   c   d"))
    }

    @Test func hashtagsLinkifyOnlyStandaloneValidGeohashesInBothFormats() {
        let viewModel = makeViewModel()
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let message = BitchatMessage(
            id: "fmt-geo-tags-1",
            sender: "alice",
            content: "#U4PRU #swift #a foo#u4pru #0123456789bcd",
            timestamp: Date(),
            isRelay: false
        )

        for formatted in [
            formatter.formatMessageBody(message, colorScheme: .dark),
            formatter.formatMessageAsText(message, colorScheme: .dark)
        ] {
            let geoLinks = formatted.runs
                .compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                .filter { $0.scheme == "bitchat" && $0.host == "geohash" }
            #expect(geoLinks.map(\.absoluteString) == ["bitchat://geohash/u4pru"])
        }
    }

    @Test func mentionsWithSuffixHighlightOnlyMatchingOwnIdentity() {
        let transport = MockTransport()
        transport.myPeerID = PeerID(str: "deadbeef01234567")
        let viewModel = makeViewModel(transport: transport)
        viewModel.nickname = "jack"
        let ownSuffix = String(viewModel.meshService.myPeerID.id.prefix(4))
        let wrongSuffix = ownSuffix == "ffff" ? "0000" : "ffff"
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let message = BitchatMessage(
            id: "fmt-mention-suffix-1",
            sender: "bob",
            content: "hi @jack#\(ownSuffix) and @jack#\(wrongSuffix)",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "00000000000000b2"),
            mentions: ["jack"]
        )

        let body = formatter.formatMessageBody(message, colorScheme: .light)
        let selfColor = PeerColorContrast.selfColor(isDark: false)
        let palette = AppTheme.liquidGlass.palette(for: .light)

        var mentionColors: [String: Color?] = [:]
        var lastToken = ""
        for run in body.runs {
            let slice = String(body[run.range].characters)
            let color = run.attributes[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self]
            if slice == "@jack" {
                lastToken = slice
                mentionColors[lastToken] = color
            } else if slice == "#\(ownSuffix)" || slice == "#\(wrongSuffix)" {
                mentionColors["@jack" + slice] = mentionColors[lastToken] ?? nil
            }
        }
        #expect(mentionColors["@jack#\(ownSuffix)"] == selfColor)
        #expect(mentionColors["@jack#\(wrongSuffix)"] == palette.accentBlue)
    }

    @Test func oversizedMessagesBypassRichTokenFormatting() {
        let viewModel = makeViewModel()
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let oversized = "see https://bitchat.free #u4pru " + String(repeating: "x", count: 4050)
        let message = BitchatMessage(
            id: "fmt-oversized-1",
            sender: "bob",
            content: oversized,
            timestamp: Date(),
            isRelay: false
        )

        for formatted in [
            formatter.formatMessageBody(message, colorScheme: .dark),
            formatter.formatMessageAsText(message, colorScheme: .dark)
        ] {
            let nonSenderLinks = formatted.runs
                .compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                .filter { $0.scheme != "bitchat" || $0.host != "user" }
            #expect(nonSenderLinks.isEmpty)
        }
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
}
