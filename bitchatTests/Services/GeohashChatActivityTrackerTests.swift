//
// GeohashChatActivityTrackerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

@MainActor
struct GeohashChatActivityTrackerTests {

    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTracker(window: TimeInterval = 900, now: Date? = nil) -> (GeohashChatActivityTracker, (Date) -> Void) {
        var currentNow = now ?? baseDate
        let tracker = GeohashChatActivityTracker(window: window, now: { currentNow })
        return (tracker, { currentNow = $0 })
    }

    private func channel(_ geohash: String, _ level: GeohashChannelLevel) -> GeohashChannel {
        GeohashChannel(level: level, geohash: geohash)
    }

    @Test
    func recordsAndCountsMessagesInWindow() {
        let (tracker, _) = makeTracker()
        tracker.recordChatMessage(geohash: "9Q8YY", senderName: "alice#ab12", content: "hi", timestamp: baseDate)
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "bob#cd34", content: "yo", timestamp: baseDate)

        #expect(tracker.messageCount(for: "9q8yy") == 2)
        #expect(tracker.lastMessage(for: "9q8YY")?.senderName == "bob#cd34")
    }

    @Test
    func dropsMessagesOlderThanWindow() {
        let (tracker, advance) = makeTracker(window: 900)
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "alice#ab12", content: "hi", timestamp: baseDate)

        advance(baseDate.addingTimeInterval(901))

        #expect(tracker.messageCount(for: "9q8yy") == 0)
        #expect(tracker.lastMessage(for: "9q8yy") == nil)
    }

    @Test
    func ignoresMessagesAlreadyOutsideWindow() {
        let (tracker, _) = makeTracker(window: 900)
        tracker.recordChatMessage(
            geohash: "9q8yy",
            senderName: "alice#ab12",
            content: "old",
            timestamp: baseDate.addingTimeInterval(-1000)
        )

        #expect(tracker.messageCount(for: "9q8yy") == 0)
    }

    @Test
    func keepsNewestPreview() {
        let (tracker, _) = makeTracker()
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "a#1111", content: "newer", timestamp: baseDate)
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "b#2222", content: "older", timestamp: baseDate.addingTimeInterval(-60))

        #expect(tracker.lastMessage(for: "9q8yy")?.content == "newer")
        #expect(tracker.messageCount(for: "9q8yy") == 2)
    }

    @Test
    func mostActivePicksBusiestChannel() {
        let (tracker, _) = makeTracker()
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "a#1111", content: "one", timestamp: baseDate)
        tracker.recordChatMessage(geohash: "9q8", senderName: "b#2222", content: "two", timestamp: baseDate)
        tracker.recordChatMessage(geohash: "9q8", senderName: "c#3333", content: "three", timestamp: baseDate)

        let channels = [channel("9q8yy", .city), channel("9q8", .province)]
        let best = tracker.mostActiveConversation(among: channels)

        #expect(best?.channel.geohash == "9q8")
        #expect(best?.messageCount == 2)
    }

    @Test
    func mostActiveTieGoesToMoreLocalChannel() {
        let (tracker, _) = makeTracker()
        tracker.recordChatMessage(geohash: "9q8yyzz1", senderName: "a#1111", content: "local", timestamp: baseDate)
        tracker.recordChatMessage(geohash: "9q", senderName: "b#2222", content: "regional", timestamp: baseDate)

        let channels = [channel("9q", .region), channel("9q8yyzz1", .building)]
        let best = tracker.mostActiveConversation(among: channels)

        #expect(best?.channel.geohash == "9q8yyzz1")
    }

    @Test
    func mostActiveIsNilWithoutMessages() {
        let (tracker, _) = makeTracker()
        #expect(tracker.mostActiveConversation(among: [channel("9q8yy", .city)]) == nil)
    }

    @Test
    func clearRemovesEverything() {
        let (tracker, _) = makeTracker()
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "a#1111", content: "hi", timestamp: baseDate)
        tracker.clear()

        #expect(tracker.messageCount(for: "9q8yy") == 0)
        #expect(tracker.mostActiveConversation(among: [channel("9q8yy", .city)]) == nil)
    }

    @Test
    func staleGeohashesAreEvictedNotJustEmptied() {
        let (tracker, advance) = makeTracker(window: 900)
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "a#1111", content: "old region", timestamp: baseDate)
        #expect(tracker._trackedGeohashCountForTesting == 1)

        // Move well past the window, then record activity in a different
        // geohash — this should sweep the now-stale "9q8yy" entry out of
        // memory instead of leaving an empty-but-present dictionary entry.
        advance(baseDate.addingTimeInterval(901))
        tracker.recordChatMessage(geohash: "9r1zz", senderName: "b#2222", content: "new region", timestamp: baseDate.addingTimeInterval(901))

        #expect(tracker._trackedGeohashCountForTesting == 1)
        #expect(tracker.messageCount(for: "9q8yy") == 0)
        #expect(tracker.messageCount(for: "9r1zz") == 1)
    }

    @Test
    func activeGeohashSurvivesSweepEvenWhenMomentarilyEmpty() {
        // The geohash currently being recorded to is exempt from the sweep,
        // so recording its own first message never evicts itself.
        let (tracker, _) = makeTracker(window: 900)
        tracker.recordChatMessage(geohash: "9q8yy", senderName: "a#1111", content: "hi", timestamp: baseDate)

        #expect(tracker._trackedGeohashCountForTesting == 1)
        #expect(tracker.messageCount(for: "9q8yy") == 1)
    }

    @Test
    func emptyStatePreviewSnippetFormatsWireControlsMediaRepliesMultilineAndCashu() throws {
        // Reaction control syntax formats cleanly instead of leaking raw `[react:…]`.
        #expect(MeshEmptyStateView.formattedPreviewSnippet(for: "[react:7831339C:🔥]") == "Reacted 🔥")

        // Quoted replies unwrap to their body and collapse interior line breaks.
        #expect(
            MeshEmptyStateView.formattedPreviewSnippet(for: "> @alice: earlier line\nmeet at\nthe fountain")
                == "meet at the fountain"
        )

        // Encrypted remote media markers and local attachment prefixes show human media labels.
        let plaintext = Data("jpeg-bytes".utf8)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
        let remoteImageMarker = try EncryptedRemoteMedia.encodeMarker(
            EncryptedRemoteMediaDescriptor(
                v: 1,
                u: "https://blossom.example/\(sealed.cipherSha256Hex)",
                k: Base64URLCoding.encode(sealed.keyData),
                h: sealed.cipherSha256Hex,
                p: sealed.plainSha256Hex,
                m: "image/jpeg",
                n: "photo.jpg",
                s: plaintext.count
            )
        )
        #expect(
            MeshEmptyStateView.formattedPreviewSnippet(for: remoteImageMarker)
                == MessageInteractionCodec.formattedPreview(for: remoteImageMarker)
        )
        #expect(!MeshEmptyStateView.formattedPreviewSnippet(for: remoteImageMarker).contains("bitchat-media"))
        #expect(
            MeshEmptyStateView.formattedPreviewSnippet(for: "[voice] 11111111-2222-3333-4444-555555555555.m4a")
                == MessageInteractionCodec.formattedPreview(for: "[voice] 11111111-2222-3333-4444-555555555555.m4a")
        )

        // Cashu bearer tokens are redacted before surfacing on the Nearby screen.
        let cashuPayload = "cashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlIiwicHJvb2ZzIjpbXX1dfQ"
        #expect(MeshEmptyStateView.formattedPreviewSnippet(for: cashuPayload) == "Cashu ecash")

        // Long formatted prose still truncates at `uiGeoNotifySnippetMaxLen` with an ellipsis.
        let longReply = "> @alice: hi\n" + String(repeating: "x", count: TransportConfig.uiGeoNotifySnippetMaxLen + 15)
        #expect(
            MeshEmptyStateView.formattedPreviewSnippet(for: longReply)
                == String(repeating: "x", count: TransportConfig.uiGeoNotifySnippetMaxLen) + "…"
        )
    }
}
