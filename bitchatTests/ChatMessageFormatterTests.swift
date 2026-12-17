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

    @Test func formatMessageAsTextAndBodyHandleRichTokensConsistently() throws {
        let viewModel = makeViewModel()
        viewModel.nickname = "jack"
        let mySuffix = String(viewModel.meshService.myPeerID.id.prefix(4))
        let formatter = ChatMessageFormatter(viewModel: viewModel)

        let peerID = PeerID(str: "0123456789abcdef")
        let cashuToken = "cashuA" + String(repeating: "a", count: 44)
        let bolt11 = "lnbc100n1" + String(repeating: "q", count: 55)
        let rich = BitchatMessage(
            id: "fmt-tokens-1",
            sender: "alice#1234",
            content: "hi @jack#\(mySuffix) @jack#ffff foo#u4pru #u4pru #mesh \(cashuToken) lightning:\(bolt11) https://bitchat.free",
            timestamp: Date(timeIntervalSince1970: 1_700_000_500),
            isRelay: false,
            senderPeerID: peerID,
            mentions: ["jack"]
        )

        let text = formatter.formatMessageAsText(rich, colorScheme: .dark, theme: .matrix)
        let body = formatter.formatMessageBody(rich, colorScheme: .dark, theme: .liquidGlass)

        let expectedGeoURL = try #require(URL(string: "bitchat://geohash/u4pru"))
        let expectedWebURL = try #require(URL(string: "https://bitchat.free"))
        let expectedTextBody = "hi @jack#\(mySuffix) @jack#ffff foo#u4pru #u4pru #mesh     https://bitchat.free"
        #expect(String(body.characters) == expectedTextBody)
        #expect(String(text.characters) == "<@alice#1234> \(expectedTextBody) [\(rich.formattedTimestamp)]")

        let textGeoLinks = text.runs.compactMap { run -> URL? in
            String(text[run.range].characters) == "#u4pru"
                ? run.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self]
                : nil
        }
        let bodyGeoLinks = body.runs.compactMap { run -> URL? in
            String(body[run.range].characters) == "#u4pru"
                ? run.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self]
                : nil
        }
        #expect(textGeoLinks == [expectedGeoURL])
        #expect(bodyGeoLinks == [expectedGeoURL])

        let bodyWebLinks = body.runs.compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
        #expect(bodyWebLinks.contains(expectedWebURL))

        let selfColor = PeerColorContrast.selfColor(isDark: true)
        let selfMentionRuns = body.runs.filter { String(body[$0.range].characters) == "@jack" }
        #expect(selfMentionRuns.count == 2)
        #expect(selfMentionRuns[0].attributes[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] == selfColor)
        #expect(selfMentionRuns[1].attributes[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] != selfColor)

        // False-positive content hints with no regex matches preserve exact plain text.
        let falseHint = BitchatMessage(
            id: "fmt-false-hint",
            sender: "bob",
            content: "foo://bar #! lnbc",
            timestamp: Date(timeIntervalSince1970: 1_700_000_600),
            isRelay: false,
            senderPeerID: peerID
        )
        #expect(String(formatter.formatMessageBody(falseHint, colorScheme: .light).characters) == "foo://bar #! lnbc")
        #expect(String(formatter.formatMessageAsText(falseHint, colorScheme: .light).characters) == "<@bob> foo://bar #! lnbc [\(falseHint.formattedTimestamp)]")
    }

    @Test func verifiedSealAppearsInPublicHeadersAndOmitsInPrivateChats() throws {
        let viewModel = makeViewModel()
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let peerID = PeerID(str: "0123456789abcdef")
        let noiseKey = Data(repeating: 0x42, count: 32)
        let fingerprint = noiseKey.sha256Fingerprint()
        let transport = try #require(viewModel.meshService as? MockTransport)
        transport.peerFingerprints[peerID] = fingerprint
        viewModel.peerIdentityStore.setVerified(fingerprint, verified: true)

        let publicMsg = BitchatMessage(
            id: "fmt-vf-pub",
            sender: "alice#1234",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: false,
            senderPeerID: peerID
        )
        #expect(String(formatter.formatMessageAsText(publicMsg, colorScheme: .dark).characters).hasPrefix("<@alice#1234 ✓> "))
        #expect(String(formatter.formatMessageHeader(publicMsg, colorScheme: .dark).characters) == "<@alice#1234 ✓> ")
        #expect(String(formatter.formatModernSenderName(publicMsg, colorScheme: .dark).characters) == "alice#1234 ✓")

        let privateMsg = BitchatMessage(
            id: "fmt-vf-dm",
            sender: "alice#1234",
            content: "secret",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peerID
        )
        #expect(String(formatter.formatMessageAsText(privateMsg, colorScheme: .dark).characters).hasPrefix("<@alice#1234> "))
        #expect(String(formatter.formatMessageHeader(privateMsg, colorScheme: .dark).characters) == "<@alice#1234> ")
        #expect(String(formatter.formatModernSenderName(privateMsg, colorScheme: .dark).characters) == "alice#1234")
    }

    // MARK: - Helpers

    private func makeViewModel() -> ChatViewModel {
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
            transport: MockTransport(),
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
