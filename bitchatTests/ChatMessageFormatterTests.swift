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

    /// One people-sheet render asks for a color per row. Each lookup used to
    /// rebuild the palette from a fresh roster scan, making the sheet O(N²):
    /// 60 rows cost 3,600 block checks before a single row was laid out.
    @Test func geohashColorLookupsDoNotRescanTheRoster() {
        let viewModel = makeViewModel()
        let pubkeys = seedParticipants(60, in: viewModel)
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
    @Test func paletteTracksMembershipChangesWithoutRecoloringExistingRows() {
        let viewModel = makeViewModel()
        let pubkeys = seedParticipants(10, in: viewModel)
        let before = pubkeys.map { viewModel.colorForNostrPubkey($0, isDark: true) }

        let newcomer = String(format: "%064x", 0xfeed)
        viewModel.participantTracker.recordParticipant(pubkeyHex: newcomer, geohash: geohash)

        // Palette colors use the configured saturation, which the hash
        // fallback can never produce exactly, so inequality proves a slot.
        #expect(viewModel.colorForNostrPubkey(newcomer, isDark: true) != Color(peerSeed: "nostr:" + newcomer, isDark: true))
        #expect(pubkeys.map { viewModel.colorForNostrPubkey($0, isDark: true) } == before)
    }

    @Test func formatMessageBodyAndHeaderHandleMentionsHashtagsURLsAndSystemMessages() {
        let viewModel = makeViewModel()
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
        let pubkeys = seedParticipants(3, in: viewModel)
        viewModel.locationPresenceStore.setNickname("GeoAlice", for: pubkeys[0])
        viewModel.participantTracker.noteDisplayNameChanged(pubkeyHex: pubkeys[0])
        _ = formatter.colorForSenderName("GeoAlice", isDark: true)
        let unknownColor = formatter.colorForSenderName("TotallyUnknownPeer", isDark: false)
        #expect(unknownColor == Color(peerSeed: "totallyunknownpeer", isDark: false))
    }

    @Test func classicAndModernFormattersShareRichTokenAndMentionSemantics() throws {
        let transport = MockTransport()
        transport.myPeerID = PeerID(str: "a1b2c3d4e5f60708")
        let viewModel = makeViewModel(transport: transport)
        viewModel.nickname = "jack"
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let mySuffix = String(viewModel.meshService.myPeerID.id.prefix(4))
        let wrongSuffix = "0000"
        let peerID = PeerID(str: "0123456789abcdef")

        let cashu = "cashuA" + String(repeating: "a", count: 44)
        let bolt11 = "lnbc1" + String(repeating: "q", count: 55)
        let lnurl = "lnurl1" + String(repeating: "p", count: 24)
        let content = "hi @jack#\(mySuffix) and @jack#\(wrongSuffix) @alice#1234 #u4pru #updates https://bitchat.free/pay \(cashu) \(bolt11) \(lnurl)"
        let message = BitchatMessage(
            id: "fmt-parity-1",
            sender: "alice#1234",
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_700_010_000),
            isRelay: false,
            senderPeerID: peerID,
            mentions: ["jack"]
        )

        let classic = formatter.formatMessageAsText(message, colorScheme: .dark, theme: .matrix)
        let modern = formatter.formatMessageBody(message, colorScheme: .dark, theme: .liquidGlass)

        // Payment tokens collapse to a single spacer in both modes.
        #expect(!String(classic.characters).contains("cashuA"))
        #expect(!String(classic.characters).contains("lnbc1"))
        #expect(!String(classic.characters).contains("lnurl1"))
        #expect(!String(modern.characters).contains("cashuA"))
        #expect(!String(modern.characters).contains("lnbc1"))
        #expect(!String(modern.characters).contains("lnurl1"))

        let geohashURL = try #require(URL(string: "bitchat://geohash/u4pru"))
        let webURL = try #require(URL(string: "https://bitchat.free/pay"))
        let expectedSelfColor = PeerColorContrast.selfColor(isDark: true)

        func links(in text: AttributedString) -> [URL] {
            text.runs.compactMap(\.link)
        }
        func runColor(_ substring: String, in text: AttributedString) -> Color? {
            for run in text.runs where String(text[run.range].characters) == substring {
                return run.foregroundColor
            }
            return nil
        }

        // Geohash hashtag & URL are linkified; @alice#1234 and #updates are not.
        #expect(links(in: modern) == [geohashURL, webURL])
        #expect(links(in: classic).contains(geohashURL))
        #expect(links(in: classic).contains(webURL))
        #expect(!links(in: modern).contains(where: { $0.absoluteString.contains("1234") }))

        // Only the suffix matching our own ID gets self-mention highlight color.
        #expect(runColor("@jack", in: classic) == expectedSelfColor)
        #expect(runColor("#\(mySuffix)", in: classic) == expectedSelfColor.opacity(0.6))
        #expect(runColor("#\(wrongSuffix)", in: classic) != expectedSelfColor.opacity(0.6))

        #expect(runColor("@jack", in: modern) == expectedSelfColor)
        #expect(runColor("#\(mySuffix)", in: modern) == expectedSelfColor.opacity(0.65))
        #expect(runColor("#\(wrongSuffix)", in: modern) != expectedSelfColor.opacity(0.65))
    }

    @Test func senderLabelsEmitVerifiedSealOnlyForNonPrivateMessages() {
        let transport = MockTransport()
        let viewModel = makeViewModel(transport: transport)
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let peerID = PeerID(str: "0011223344556677")
        let fingerprint = "verified-test-fingerprint"
        transport.peerFingerprints[peerID] = fingerprint
        viewModel.peerIdentityStore.setVerified(fingerprint, verified: true)

        let publicMsg = BitchatMessage(
            id: "fmt-verified-pub",
            sender: "alice#1234",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: false,
            senderPeerID: peerID
        )
        let privateMsg = BitchatMessage(
            id: "fmt-verified-dm",
            sender: "alice#1234",
            content: "secret",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )

        #expect(String(formatter.formatMessageAsText(publicMsg, colorScheme: .dark).characters).contains("✓"))
        #expect(String(formatter.formatMessageHeader(publicMsg, colorScheme: .dark).characters).contains("✓"))
        #expect(String(formatter.formatModernSenderName(publicMsg, colorScheme: .dark).characters).contains("✓"))

        #expect(!String(formatter.formatMessageAsText(privateMsg, colorScheme: .dark).characters).contains("✓"))
        #expect(!String(formatter.formatMessageHeader(privateMsg, colorScheme: .dark).characters).contains("✓"))
        #expect(!String(formatter.formatModernSenderName(privateMsg, colorScheme: .dark).characters).contains("✓"))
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
            locationManager: LocationChannelManager(storage: locationStorage)
        )
    }

    private func seedParticipants(_ count: Int, in viewModel: ChatViewModel) -> [String] {
        let tracker = viewModel.participantTracker
        tracker.setActiveGeohash(geohash)
        let pubkeys = (1...count).map { String(format: "%064x", $0) }
        for pubkey in pubkeys {
            tracker.recordParticipant(pubkeyHex: pubkey, geohash: geohash)
        }
        return pubkeys
    }
}
