//
// ProductPolishTests.swift
// bitchatTests
//
// Coverage for mesh reaction cross-device ID matching, encrypted remote Blossom
// media sealing/opening/tamper checks/previews, and Universal Link invites.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct ProductPolishTests {

    // MARK: - Mesh Reactions

    @Test func meshReactionsMatchAcrossSenderAndReceiverStableIDs() {
        let senderPeer = PeerID(str: "0102030405060708")
        let responderPeer = PeerID(str: "a1b2c3d4e5f60718")
        let ts = Date(timeIntervalSince1970: 1_730_000_000.250)
        let stableID = MeshMessageIdentity.stableID(
            senderIDHex: senderPeer.toShort().id,
            timestampMs: MeshMessageIdentity.millisecondTimestamp(ts),
            content: "hello mesh"
        )

        // Sender's local echo uses deterministic stableID (or even an archived echo ID)
        let localEcho = BitchatMessage(
            id: stableID,
            sender: "alice",
            content: "hello mesh",
            timestamp: ts,
            isRelay: false,
            senderPeerID: senderPeer
        )

        // Receiver reacts using the same MeshMessageIdentity short ID
        let reactionPayload = MessageInteractionCodec.encodeReaction(
            emoji: "🔥",
            toMessageID: stableID
        )
        let reactionMsg = BitchatMessage(
            id: UUID().uuidString,
            sender: "bob",
            content: reactionPayload,
            timestamp: ts.addingTimeInterval(2),
            isRelay: false,
            senderPeerID: responderPeer
        )

        let summary = MessageInteractionCodec.aggregateReactions(
            in: [localEcho, reactionMsg],
            isCurrentUser: { $0.senderPeerID == senderPeer }
        )

        #expect(summary.consumedControlMessageIDs.contains(reactionMsg.id))
        let reactions = summary.reactionsByMessageID[localEcho.id]
        #expect(reactions?.count == 1)
        #expect(reactions?.first?.emoji == "🔥")
        #expect(reactions?.first?.count == 1)
        #expect(reactions?.first?.includesCurrentUser == false)
    }

    @Test func meshReactionsMatchArchivedEchoMessages() {
        let senderPeer = PeerID(str: "0102030405060708")
        let ts = Date(timeIntervalSince1970: 1_730_000_100.500)
        let archivedEcho = BitchatMessage(
            id: "echo-local-1234",
            sender: "alice",
            content: "earlier message",
            timestamp: ts,
            isRelay: false,
            senderPeerID: senderPeer
        )

        let targetID = MessageInteractionCodec.reactionTargetID(for: archivedEcho)
        #expect(!targetID.hasPrefix("echo-"))

        let reactionPayload = MessageInteractionCodec.encodeReaction(
            emoji: "👍",
            toMessageID: targetID
        )
        let reactionMsg = BitchatMessage(
            id: UUID().uuidString,
            sender: "bob",
            content: reactionPayload,
            timestamp: ts.addingTimeInterval(5),
            isRelay: false,
            senderPeerID: PeerID(str: "1122334455667788")
        )

        let summary = MessageInteractionCodec.aggregateReactions(
            in: [archivedEcho, reactionMsg],
            isCurrentUser: { _ in false }
        )

        #expect(summary.reactionsByMessageID[archivedEcho.id]?.first?.emoji == "👍")
    }

    // MARK: - Reaction Cache Parity

    @Test @MainActor func reactionCacheMatchesAggregateForInOrderTimeline() {
        let first = parityLine("aaaa0001-first", from: "alice", "lunch?")
        let second = parityLine("bbbb0002-second", from: "bob", "sure")
        let timeline = [
            first,
            parityLine("r1", from: "bob", reactionText("👍", to: first)),
            parityLine("r2", from: "me", reactionText("❤️", to: first)),
            second,
            parityLine("r3", from: "carol", reactionText("👍", to: second))
        ]

        let summary = expectReactionCacheParity(growingPrefixes(of: timeline))

        #expect(summary.reactionsByMessageID[first.id] == [
            AggregatedReaction(emoji: "👍", count: 1, includesCurrentUser: false),
            AggregatedReaction(emoji: "❤️", count: 1, includesCurrentUser: true)
        ])
        #expect(summary.reactionsByMessageID[second.id]?.map(\.emoji) == ["👍"])
    }

    @Test @MainActor func reactionCacheMatchesAggregateWhenReactionArrivesBeforeTarget() {
        let anchor = parityLine("cccc0003-anchor", from: "alice", "first")
        let late = parityLine("dddd0004-late", from: "carol", "late target")
        let timeline = [
            anchor,
            parityLine("r1", from: "bob", reactionText("🔥", to: late)),
            late,
            parityLine("r2", from: "me", reactionText("🔥", to: late))
        ]

        let summary = expectReactionCacheParity(growingPrefixes(of: timeline))

        #expect(summary.reactionsByMessageID[late.id] == [
            AggregatedReaction(emoji: "🔥", count: 2, includesCurrentUser: true)
        ])
    }

    @Test @MainActor func reactionCacheMatchesAggregateWhenReactionTogglesOff() {
        let alice = PeerID(str: "1111111111111111")
        let bob = PeerID(str: "2222222222222222")
        let target = parityLine("abcd1234-full-id", from: "alice", "Dinner at 7?", peer: alice)
        let second = parityLine("eeee0005-second", from: "alice", "Or at 8?", peer: alice)
        // r1-r5 copy the Phase1FeaturesTests toggle timeline.
        // r6 and r7 add and then remove the only reaction on the second line.
        let timeline = [
            target,
            parityLine("r1", from: "bob", reactionText("👍", to: target), peer: bob),
            parityLine("r2", from: "me", reactionText("👍", to: target), peer: alice),
            parityLine("r3", from: "me", reactionText("❤️", to: target), peer: alice),
            parityLine("r4", from: "me", reactionText("❤️", to: target), peer: alice),
            parityLine("r5", from: "bob", "[react:deadbeef:🔥]", peer: bob),
            second,
            parityLine("r6", from: "bob", reactionText("🔥", to: second), peer: bob),
            parityLine("r7", from: "bob", reactionText("🔥", to: second), peer: bob)
        ]

        let summary = expectReactionCacheParity(growingPrefixes(of: timeline))

        #expect(summary.reactionsByMessageID[target.id] == [
            AggregatedReaction(emoji: "👍", count: 2, includesCurrentUser: true)
        ])
        #expect(summary.reactionsByMessageID[second.id] == nil)
        #expect(summary.consumedControlMessageIDs == ["r1", "r2", "r3", "r4", "r5", "r6", "r7"])
    }

    @Test @MainActor func reactionCacheMatchesAggregateForManyUsersWithOneEmoji() {
        let target = parityLine("ffff0006-party", from: "alice", "party at 9")
        let timeline = [
            target,
            parityLine("r1", from: "bob", reactionText("👍", to: target)),
            parityLine("r2", from: "carol", reactionText("👍", to: target)),
            parityLine("r3", from: "me", reactionText("👍", to: target)),
            parityLine("r4", from: "dave", reactionText("👍", to: target)),
            parityLine("r5", from: "carol", reactionText("👍", to: target))
        ]

        let summary = expectReactionCacheParity(growingPrefixes(of: timeline))

        #expect(summary.reactionsByMessageID[target.id] == [
            AggregatedReaction(emoji: "👍", count: 3, includesCurrentUser: true)
        ])
    }

    @Test @MainActor func reactionCacheMatchesAggregateWhenOldestMessagesDropOut() {
        let oldest = parityLine("1111aaaa-oldest", from: "alice", "old news")
        let reacted = parityLine("2222bbbb-reacted", from: "bob", "still here")
        let newer = parityLine("3333cccc-newer", from: "carol", "new message")
        let newest = parityLine("4444dddd-newest", from: "alice", "last message")
        let carolThumbs = parityLine("r1", from: "carol", reactionText("👍", to: reacted))
        let fireOnOldest = parityLine("r2", from: "dave", reactionText("🔥", to: oldest))
        let myThumbs = parityLine("r3", from: "me", reactionText("👍", to: newer))

        // A fixed window of 4: each render drops the oldest line and adds one.
        // Step 1 drops a line with no reactions; steps 2 and 3 drop a reacted target and a reaction.
        let summary = expectReactionCacheParity([
            [oldest, reacted, carolThumbs, newer],
            [reacted, carolThumbs, newer, fireOnOldest],
            [carolThumbs, newer, fireOnOldest, myThumbs],
            [newer, fireOnOldest, myThumbs, newest]
        ])

        #expect(summary.reactionsByMessageID == [
            newer.id: [AggregatedReaction(emoji: "👍", count: 1, includesCurrentUser: true)]
        ])
        #expect(summary.consumedControlMessageIDs == [fireOnOldest.id, myThumbs.id])
    }

    /// DM and group message IDs come from UUID().uuidString, which is uppercase.
    /// Reactions are looked up in lowercase, so the ID-prefix index must hold
    /// lowercase keys. A key in another case never matches, and the cache then
    /// computes the stable-ID aliases of every message to find the target.
    /// The targets here are public lines with a sender peer, so such an alias
    /// would show up as an extra key.
    @Test @MainActor func reactionCacheIndexesUppercaseMessageIDsInLowercase() {
        let peer = PeerID(str: "0102030405060708")
        let isMe: (BitchatMessage) -> Bool = { _ in false }
        func meshLine(_ id: String, _ content: String) -> BitchatMessage {
            BitchatMessage(
                id: id,
                sender: "alice",
                content: content,
                timestamp: Date(timeIntervalSince1970: 1_730_000_300),
                isRelay: false,
                senderPeerID: peer
            )
        }
        let first = meshLine("ABCDEF12-3456-4789-ABCD-EF0123456789", "dinner?")
        let firstReaction = parityLine("r1", from: "bob", reactionText("👍", to: first))
        let appended = meshLine("FEDCBA98-7654-4321-ABCD-EF0123456789", "at 8")
        let appendedReaction = parityLine("r2", from: "bob", reactionText("🔥", to: appended))
        let cache = MessageReactionSummaryCache()

        // Full build: the ID prefix alone finds the target, so no alias is added.
        let built = cache.summary(contextKey: "mesh", messages: [first, firstReaction], isCurrentUser: isMe)
        #expect(built.reactionsByMessageID[first.id] == [
            AggregatedReaction(emoji: "👍", count: 1, includesCurrentUser: false)
        ])
        #expect(cache.shortIDIndexKeysForTesting == ["abcdef12"])

        // Tail append of a new target.
        _ = cache.summary(contextKey: "mesh", messages: [first, firstReaction, appended], isCurrentUser: isMe)
        #expect(cache.shortIDIndexKeysForTesting == ["abcdef12", "fedcba98"])

        let updated = cache.summary(
            contextKey: "mesh",
            messages: [first, firstReaction, appended, appendedReaction],
            isCurrentUser: isMe
        )
        #expect(updated.reactionsByMessageID[appended.id] == [
            AggregatedReaction(emoji: "🔥", count: 1, includesCurrentUser: false)
        ])
        #expect(cache.shortIDIndexKeysForTesting == ["abcdef12", "fedcba98"])
    }

    /// Gives the snapshots to one cache in order, as MessageListView does on each render.
    /// Each result must equal aggregateReactions on the same messages.
    private func expectReactionCacheParity(
        _ snapshots: [[BitchatMessage]],
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> MessageInteractionCodec.ReactionSummary {
        let isMe: (BitchatMessage) -> Bool = { $0.sender == "me" }
        let cache = MessageReactionSummaryCache()
        var latest = MessageInteractionCodec.ReactionSummary(reactionsByMessageID: [:], consumedControlMessageIDs: [])
        for (step, messages) in snapshots.enumerated() {
            latest = cache.summary(contextKey: "parity", messages: messages, isCurrentUser: isMe)
            let expected = MessageInteractionCodec.aggregateReactions(in: messages, isCurrentUser: isMe)
            #expect(latest.reactionsByMessageID == expected.reactionsByMessageID, "step \(step)", sourceLocation: sourceLocation)
            #expect(latest.consumedControlMessageIDs == expected.consumedControlMessageIDs, "step \(step)", sourceLocation: sourceLocation)
        }
        // A new cache sees only the last snapshot, so it takes the full-build path.
        if let messages = snapshots.last {
            let fresh = MessageReactionSummaryCache().summary(contextKey: "parity", messages: messages, isCurrentUser: isMe)
            let expected = MessageInteractionCodec.aggregateReactions(in: messages, isCurrentUser: isMe)
            #expect(fresh.reactionsByMessageID == expected.reactionsByMessageID, "full build", sourceLocation: sourceLocation)
            #expect(fresh.consumedControlMessageIDs == expected.consumedControlMessageIDs, "full build", sourceLocation: sourceLocation)
        }
        return latest
    }

    private func growingPrefixes(of timeline: [BitchatMessage]) -> [[BitchatMessage]] {
        timeline.indices.map { Array(timeline[...$0]) }
    }

    /// Private lines have no mesh-ID aliases, so each target has one short ID.
    private func parityLine(
        _ id: String,
        from sender: String,
        _ content: String,
        peer: PeerID? = nil
    ) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: sender,
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_730_000_300),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )
    }

    private func reactionText(_ emoji: String, to target: BitchatMessage) -> String {
        MessageInteractionCodec.encodeReaction(emoji: emoji, toMessageID: target.id)
    }

    // MARK: - Encrypted Remote Media

    @Test func encryptedRemoteMediaRoundTripAndTamperRejection() throws {
        let plaintext = Data("fake-jpeg-bytes-for-e2ee-test-1234567890".utf8)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)

        #expect(sealed.ciphertext != plaintext)
        #expect(sealed.keyData.count == 32)
        #expect(sealed.cipherSha256Hex.count == 64)
        #expect(sealed.plainSha256Hex.count == 64)

        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "photo.jpg",
            s: plaintext.count
        )

        let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
        #expect(marker.hasPrefix(EncryptedRemoteMedia.markerPrefix))
        let parsed = try #require(EncryptedRemoteMedia.parseMarker(from: marker))
        #expect(parsed == descriptor)

        let decrypted = try EncryptedRemoteMedia.open(ciphertext: sealed.ciphertext, descriptor: parsed)
        #expect(decrypted == plaintext)

        // Flipping a byte in ciphertext must fail SHA-256 verification
        var tampered = sealed.ciphertext
        tampered[0] ^= 0xFF
        #expect(throws: EncryptedRemoteMediaError.cipherHashMismatch) {
            _ = try EncryptedRemoteMedia.open(ciphertext: tampered, descriptor: parsed)
        }

        // Preview formatting never leaks raw marker syntax
        let photoPreview = MessageInteractionCodec.formattedPreview(for: marker, sender: "alice")
        #expect(!photoPreview.contains("[bitchat-media:"))
        #expect(photoPreview.contains("alice:"))
    }

    @Test func encryptedRemoteMediaRejectsNonHexDigestsOversizedAndSizeMismatch() throws {
        let plaintext = Data("size-and-hex-validation-payload".utf8)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
        let baseURL = "https://nostr.download/\(sealed.cipherSha256Hex)"
        let encodedKey = Base64URLCoding.encode(sealed.keyData)

        // Non-hex and fullwidth Unicode hex digests must be rejected by parseMarker.
        let nonHexH = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: String(repeating: "g", count: 64),
            p: sealed.plainSha256Hex, m: "image/jpeg", n: "photo.jpg", s: plaintext.count
        )
        #expect(EncryptedRemoteMedia.parseMarker(from: try EncryptedRemoteMedia.encodeMarker(nonHexH)) == nil)

        let fullwidthHexH = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: String(repeating: "\u{FF21}", count: 64),
            p: sealed.plainSha256Hex, m: "image/jpeg", n: "photo.jpg", s: plaintext.count
        )
        #expect(EncryptedRemoteMedia.parseMarker(from: try EncryptedRemoteMedia.encodeMarker(fullwidthHexH)) == nil)

        let nonHexP = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: sealed.cipherSha256Hex,
            p: String(repeating: "z", count: 64),
            m: "image/jpeg", n: "photo.jpg", s: plaintext.count
        )
        #expect(EncryptedRemoteMedia.parseMarker(from: try EncryptedRemoteMedia.encodeMarker(nonHexP)) == nil)

        // Oversized s (> maxPlaintextBytes) must be rejected by parseMarker and open().
        let oversized = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: sealed.cipherSha256Hex, p: sealed.plainSha256Hex,
            m: "image/jpeg", n: "photo.jpg", s: EncryptedRemoteMedia.maxPlaintextBytes + 1
        )
        #expect(EncryptedRemoteMedia.parseMarker(from: try EncryptedRemoteMedia.encodeMarker(oversized)) == nil)
        #expect(throws: EncryptedRemoteMediaError.payloadTooLarge) {
            _ = try EncryptedRemoteMedia.open(ciphertext: sealed.ciphertext, descriptor: oversized)
        }

        // Exact maxPlaintextBytes bound passes parseMarker.
        let atLimit = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: sealed.cipherSha256Hex, p: sealed.plainSha256Hex,
            m: "image/jpeg", n: "photo.jpg", s: EncryptedRemoteMedia.maxPlaintextBytes
        )
        #expect(EncryptedRemoteMedia.parseMarker(from: try EncryptedRemoteMedia.encodeMarker(atLimit)) == atLimit)

        // Mismatched descriptor.s must fail open() even when ciphertext & plaintext hashes match.
        let wrongSize = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: sealed.cipherSha256Hex, p: sealed.plainSha256Hex,
            m: "image/jpeg", n: "photo.jpg", s: plaintext.count + 1
        )
        #expect(throws: EncryptedRemoteMediaError.sizeMismatch) {
            _ = try EncryptedRemoteMedia.open(ciphertext: sealed.ciphertext, descriptor: wrongSize)
        }

        let zeroSize = EncryptedRemoteMediaDescriptor(
            v: 1, u: baseURL, k: encodedKey,
            h: sealed.cipherSha256Hex, p: sealed.plainSha256Hex,
            m: "image/jpeg", n: "photo.jpg", s: 0
        )
        #expect(throws: EncryptedRemoteMediaError.sizeMismatch) {
            _ = try EncryptedRemoteMedia.open(ciphertext: sealed.ciphertext, descriptor: zeroSize)
        }

        // seal() enforces the same plaintext size limit.
        let oversizedPlaintext = Data(repeating: 0xAA, count: EncryptedRemoteMedia.maxPlaintextBytes + 1)
        #expect(throws: EncryptedRemoteMediaError.payloadTooLarge) {
            _ = try EncryptedRemoteMedia.seal(plaintext: oversizedPlaintext)
        }
    }

    @Test func messageRowCopySuppressesEncryptedRemoteMediaMarkers() throws {
        let plaintext = Data("private-photo-bytes".utf8)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: 1,
            u: "https://nostr.download/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "photo.jpg",
            s: plaintext.count
        )
        let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)

        let markerMessage = BitchatMessage(
            sender: "alice",
            content: marker,
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        #expect(MessageRowView.copyableText(for: markerMessage) == nil)

        // Malformed markers carrying the prefix must also stay off the clipboard.
        let malformedMarkerMessage = BitchatMessage(
            sender: "alice",
            content: "\(EncryptedRemoteMedia.markerPrefix)eyJrIjoic2VjcmV0In0]",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        #expect(MessageRowView.copyableText(for: malformedMarkerMessage) == nil)

        // Quoted replies whose body is a remote media marker must also be suppressed.
        let replyWithMarker = MessageInteractionCodec.encodeReply(
            to: MessageReplyTarget(messageID: "abc12345", sender: "bob", content: "hi"),
            body: marker
        )
        let replyMarkerMessage = BitchatMessage(
            sender: "alice",
            content: replyWithMarker,
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        #expect(MessageRowView.copyableText(for: replyMarkerMessage) == nil)

        // Regular messages and normal replies keep their copyable text unchanged.
        let plainMessage = BitchatMessage(
            sender: "alice",
            content: "hello world",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        #expect(MessageRowView.copyableText(for: plainMessage) == "hello world")

        let plainReply = MessageInteractionCodec.encodeReply(
            to: MessageReplyTarget(messageID: "abc12345", sender: "bob", content: "hi"),
            body: "see you soon"
        )
        let plainReplyMessage = BitchatMessage(
            sender: "alice",
            content: plainReply,
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        #expect(MessageRowView.copyableText(for: plainReplyMessage) == "see you soon")
    }

    @Test func encryptedRemoteMediaViewLoadStateResetsAcrossDescriptorReuse() {
        let descriptorA = EncryptedRemoteMediaDescriptor(
            v: 1,
            u: "https://nostr.download/\(String(repeating: "a", count: 64))",
            k: Base64URLCoding.encode(Data(repeating: 0x01, count: 32)),
            h: String(repeating: "a", count: 64),
            p: String(repeating: "1", count: 64),
            m: "image/jpeg",
            n: "a.jpg",
            s: 128
        )
        let descriptorB = EncryptedRemoteMediaDescriptor(
            v: 1,
            u: "https://nostr.download/\(String(repeating: "b", count: 64))",
            k: Base64URLCoding.encode(Data(repeating: 0x02, count: 32)),
            h: String(repeating: "b", count: 64),
            p: String(repeating: "2", count: 64),
            m: "image/jpeg",
            n: "b.jpg",
            s: 256
        )
        let urlA = URL(fileURLWithPath: "/tmp/a.jpg")
        let ramBytesA = Data("ephemeral-a".utf8)

        var state = EncryptedRemoteMediaMessageView.LoadState()
        #expect(state.localURL == nil)
        #expect(state.descriptorHash == nil)

        // First descriptor resolves from disk cache.
        let changedA = state.syncCachedState(
            for: descriptorA,
            isRAMOnly: false,
            isFromMe: false,
            lookupDiskURL: { $0.h == descriptorA.h ? urlA : nil },
            lookupEphemeralData: { _ in nil }
        )
        #expect(changedA)
        #expect(state.descriptorHash == descriptorA.h)
        #expect(state.localURL == urlA)
        state.loadError = "previous error"
        state.isInMemoryImageBlurred = false

        // Reusing view state for an uncached descriptor B must clear A's URL, error, and blur state.
        let changedB = state.syncCachedState(
            for: descriptorB,
            isRAMOnly: false,
            isFromMe: false,
            lookupDiskURL: { $0.h == descriptorA.h ? urlA : nil },
            lookupEphemeralData: { _ in nil }
        )
        #expect(changedB)
        #expect(state.descriptorHash == descriptorB.h)
        #expect(state.localURL == nil)
        #expect(state.inMemoryData == nil)
        #expect(state.loadError == nil)
        #expect(state.isInMemoryImageBlurred)

        // RAM-only mode must clear disk URLs without touching disk lookup, and reset across reuse.
        var diskLookupCalls = 0
        state.localURL = urlA
        let changedRAM = state.syncCachedState(
            for: descriptorA,
            isRAMOnly: true,
            isFromMe: true,
            lookupDiskURL: { _ in
                diskLookupCalls += 1
                return urlA
            },
            lookupEphemeralData: { $0.h == descriptorA.h ? ramBytesA : nil }
        )
        #expect(changedRAM)
        #expect(diskLookupCalls == 0)
        #expect(state.localURL == nil)
        #expect(state.inMemoryData == ramBytesA)
        #expect(!state.isInMemoryImageBlurred)

        let changedRAMB = state.syncCachedState(
            for: descriptorB,
            isRAMOnly: true,
            isFromMe: false,
            lookupDiskURL: { _ in
                diskLookupCalls += 1
                return urlA
            },
            lookupEphemeralData: { $0.h == descriptorA.h ? ramBytesA : nil }
        )
        #expect(changedRAMB)
        #expect(diskLookupCalls == 0)
        #expect(state.inMemoryData == nil)
        #expect(state.isInMemoryImageBlurred)
    }

    @Test @MainActor func uploadEncryptedBlobFallbackNameHandlesUppercaseAudioMIME() async throws {
        let suite = "ProductPolishTests.AudioMIME.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let identity = try NostrIdentity.generate()
        let service = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { request, _ in
                    let body = try #require(request.httpBody)
                    let hash = body.sha256Fingerprint()
                    let payload = #"{"url":"https://nostr.download/\#(hash)","sha256":"\#(hash)"}"#
                    return (Data(payload.utf8), 200)
                },
                now: { Date() }
            )
        )

        let descriptor = try await service.uploadEncryptedBlob(
            plaintext: Data("voice-note-bytes".utf8),
            mimeType: "AUDIO/MP4",
            fileName: "",
            senderIdentity: identity
        )
        #expect(descriptor.n == "media.m4a")
        #expect(descriptor.safeFileExtension == "m4a")
    }

    @Test func encryptedRemoteMediaAutoFetchRestrictedToPrivateContexts() {
        let publicMsg = BitchatMessage(
            sender: "stranger",
            content: "[bitchat-media:v1:abc]",
            timestamp: Date(),
            isRelay: false,
            isPrivate: false
        )
        let privateMsg = BitchatMessage(
            sender: "alice",
            content: "[bitchat-media:v1:abc]",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        let dmPeer = PeerID(str: "0102030405060708")
        let groupPeer = PeerID(str: "group_0102030405060708")
        let geoChatPeer = PeerID(str: "nostr:9q8yy")
        let geoDMPeer = PeerID(nostr_: String(repeating: "a", count: 64))

        #expect(!EncryptedRemoteMedia.allowsRendering(message: publicMsg, privatePeer: nil))
        #expect(!EncryptedRemoteMedia.allowsRendering(message: publicMsg, privatePeer: dmPeer))
        #expect(!EncryptedRemoteMedia.allowsRendering(message: privateMsg, privatePeer: nil))
        #expect(!EncryptedRemoteMedia.allowsRendering(message: privateMsg, privatePeer: geoChatPeer))
        #expect(EncryptedRemoteMedia.allowsRendering(message: privateMsg, privatePeer: dmPeer))
        #expect(EncryptedRemoteMedia.allowsRendering(message: privateMsg, privatePeer: groupPeer))
        #expect(EncryptedRemoteMedia.allowsRendering(message: privateMsg, privatePeer: geoDMPeer))

        // Automatic fetch requires explicit trust (or own outgoing message) and non-Stealth mode;
        // unsolicited/unverified DMs and GeoDMs require tap-to-load.
        #expect(!EncryptedRemoteMedia.allowsAutomaticFetch(message: publicMsg, privatePeer: dmPeer, isTrustedPeer: true, isStealthMode: false))
        #expect(!EncryptedRemoteMedia.allowsAutomaticFetch(message: privateMsg, privatePeer: geoChatPeer, isTrustedPeer: true, isStealthMode: false))
        #expect(!EncryptedRemoteMedia.allowsAutomaticFetch(message: privateMsg, privatePeer: dmPeer, isTrustedPeer: false, isStealthMode: false))
        #expect(!EncryptedRemoteMedia.allowsAutomaticFetch(message: privateMsg, privatePeer: geoDMPeer, isTrustedPeer: true, isStealthMode: false))
        #expect(EncryptedRemoteMedia.allowsAutomaticFetch(message: privateMsg, privatePeer: dmPeer, isTrustedPeer: true, isStealthMode: false))
        #expect(EncryptedRemoteMedia.allowsAutomaticFetch(message: privateMsg, privatePeer: groupPeer, isTrustedPeer: true, isStealthMode: false))
        #expect(!EncryptedRemoteMedia.allowsAutomaticFetch(message: privateMsg, privatePeer: dmPeer, isTrustedPeer: true, isStealthMode: true))
    }

    @Test @MainActor func panicWipeInvalidatesInFlightEncryptedMediaWrites() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-polish-panic-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let plaintext = Data("secret-voice-note-bytes-before-panic".utf8)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice.m4a",
                    s: plaintext.count
                )

                BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                let suite = "ProductPolishTests.\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suite)!
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                }

                // Trigger panic wipe while performRequest is suspended on download.
                var serviceRef: BlossomMediaService?
                let service = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            await MainActor.run {
                                _ = serviceRef?.resetForPanic()
                            }
                            return (sealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                serviceRef = service

                await #expect(throws: CancellationError.self) {
                    _ = try await service.downloadAndDecryptBlob(descriptor)
                }
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
            }
        }
    }

    @Test @MainActor func clearInvalidatesInFlightEncryptedMediaDownload() async throws {
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-polish-clear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
            let plaintext = Data("secret-photo-bytes-during-clear-\(UUID().uuidString)".utf8)
            let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
            let descriptor = EncryptedRemoteMediaDescriptor(
                v: EncryptedRemoteMediaDescriptor.currentVersion,
                u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
                k: Base64URLCoding.encode(sealed.keyData),
                h: sealed.cipherSha256Hex,
                p: sealed.plainSha256Hex,
                m: "audio/mp4",
                n: "voice.m4a",
                s: plaintext.count
            )

            BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
            let suite = "ProductPolishTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer {
                defaults.removePersistentDomain(forName: suite)
                BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
            }

            var serviceRef: BlossomMediaService?
            let service = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        await MainActor.run {
                            serviceRef?.invalidateEncryptedMediaCache(for: descriptor)
                        }
                        return (sealed.ciphertext, 200)
                    },
                    now: { Date() }
                )
            )
            serviceRef = service

            await #expect(throws: CancellationError.self) {
                _ = try await service.downloadAndDecryptBlob(descriptor)
            }
            #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
        }
    }

    @Test @MainActor func invalidateAndClearCancelsInFlightDownloadAndPurgesCaches() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-polish-wipe-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let plaintext = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "wipe.jpg",
                    s: plaintext.count
                )

                let existingPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                let existingSealed = try EncryptedRemoteMedia.seal(plaintext: existingPlain)
                let existingDescriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(existingSealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(existingSealed.keyData),
                    h: existingSealed.cipherSha256Hex,
                    p: existingSealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "existing-wipe.jpg",
                    s: existingPlain.count
                )

                let suite = "ProductPolishTests.Wipe.\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suite)!
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suite)
                }

                let existingURL = try #require(
                    BlossomMediaService.precacheDecryptedFile(plaintext: existingPlain, descriptor: existingDescriptor, defaults: defaults)
                )
                #expect(ImageDownsampler.loadDownsampledImage(from: existingURL, maxPixelSize: 64) != nil)
                #expect(ImageDownsampler.cachedImage(for: existingURL, maxPixelSize: 64) != nil)

                var serviceRef: BlossomMediaService?
                let service = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            await MainActor.run {
                                _ = serviceRef?.invalidateAndClearEncryptedRemoteMediaCache()
                            }
                            return (sealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                serviceRef = service

                await #expect(throws: CancellationError.self) {
                    _ = try await service.downloadAndDecryptData(descriptor, allowDiskCache: true)
                }
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: descriptor) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: existingDescriptor) == nil)
                #expect(ImageDownsampler.cachedImage(for: existingURL, maxPixelSize: 64) == nil)
            }
        }
    }

    @Test @MainActor func clearEncryptedRemoteMediaCacheDirectCallCancelsInFlightDownloadAndPurgesCaches() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-polish-direct-wipe-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                for allowDiskCache in [true, false] {
                    let plaintext = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                    let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                    let descriptor = EncryptedRemoteMediaDescriptor(
                        v: EncryptedRemoteMediaDescriptor.currentVersion,
                        u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
                        k: Base64URLCoding.encode(sealed.keyData),
                        h: sealed.cipherSha256Hex,
                        p: sealed.plainSha256Hex,
                        m: "image/jpeg",
                        n: "direct-wipe.jpg",
                        s: plaintext.count
                    )

                    let suite = "ProductPolishTests.DirectWipe.\(UUID().uuidString)"
                    let defaults = UserDefaults(suiteName: suite)!
                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(allowDiskCache, in: defaults)
                    defer {
                        defaults.removePersistentDomain(forName: suite)
                    }

                    let service = BlossomMediaService(
                        defaults: defaults,
                        dependencies: BlossomMediaDependencies(
                            awaitTorReady: { true },
                            isNetworkActivationAllowed: { true },
                            performRequest: { _, _ in
                                BlossomMediaService.clearEncryptedRemoteMediaCache()
                                return (sealed.ciphertext, 200)
                            },
                            now: { Date() }
                        )
                    )

                    await #expect(throws: CancellationError.self) {
                        _ = try await service.downloadAndDecryptData(descriptor, allowDiskCache: allowDiskCache)
                    }
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                    #expect(BlossomMediaService.cachedEphemeralPlaintext(for: descriptor) == nil)
                }
            }
        }
    }

    @Test @MainActor func removeCachedDecryptedFileDirectCallCancelsInFlightDownloadForDescriptor() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-polish-direct-remove-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let plaintext = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "direct-remove.jpg",
                    s: plaintext.count
                )

                let suite = "ProductPolishTests.DirectRemove.\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suite)!
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suite)
                }

                let service = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
                            return (sealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )

                await #expect(throws: CancellationError.self) {
                    _ = try await service.downloadAndDecryptData(descriptor, allowDiskCache: true)
                }
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: descriptor) == nil)
            }
        }
    }

    @Test @MainActor func pruneEncryptedRemoteMediaCacheKeepsRetainedPurgesDecodedCachesAndFencesDownloads() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-prune-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: isolatedDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: isolatedDir) }

            let suite = "ProductPolishTests.Prune.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
            defer { defaults.removePersistentDomain(forName: suite) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedDir) {
                let keptPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                let keptSealed = try EncryptedRemoteMedia.seal(plaintext: keptPlain)
                let keptDesc = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(keptSealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(keptSealed.keyData),
                    h: keptSealed.cipherSha256Hex,
                    p: keptSealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "kept.jpg",
                    s: keptPlain.count
                )
                let keptFileName = try #require(BlossomMediaService.decryptedCacheFileName(for: keptDesc))
                let keptURL = isolatedDir.appendingPathComponent(keptFileName)
                try keptPlain.write(to: keptURL, options: .atomic)

                // Valid minimal 16-bit mono PCM WAV so WaveformCache.shared decodes and caches it.
                var wav = Data()
                let sampleCount: UInt32 = 800
                let dataSize = sampleCount * 2
                let riffSize = 36 + dataSize
                wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
                withUnsafeBytes(of: riffSize.littleEndian) { wav.append(contentsOf: $0) }
                wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
                wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
                withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // PCM
                withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // mono
                withUnsafeBytes(of: UInt32(16_000).littleEndian) { wav.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(32_000).littleEndian) { wav.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(2).littleEndian) { wav.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(16).littleEndian) { wav.append(contentsOf: $0) }
                wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
                withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
                for i in 0..<Int(sampleCount) {
                    let sample = Int16(sin(Double(i) * 0.2) * 16_000)
                    withUnsafeBytes(of: sample.littleEndian) { wav.append(contentsOf: $0) }
                }
                let orphanSealed = try EncryptedRemoteMedia.seal(plaintext: wav)
                let orphanDesc = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(orphanSealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(orphanSealed.keyData),
                    h: orphanSealed.cipherSha256Hex,
                    p: orphanSealed.plainSha256Hex,
                    m: "audio/wav",
                    n: "orphan.wav",
                    s: wav.count
                )
                let orphanFileName = try #require(BlossomMediaService.decryptedCacheFileName(for: orphanDesc))
                let orphanURL = isolatedDir.appendingPathComponent(orphanFileName)
                try wav.write(to: orphanURL, options: .atomic)
                defer { WaveformCache.shared.purge(url: orphanURL) }

                let waveformLoaded = await withCheckedContinuation { continuation in
                    WaveformCache.shared.waveformAndDuration(for: orphanURL, bins: 16) { samples, duration in
                        continuation.resume(returning: !samples.isEmpty && duration > 0)
                    }
                }
                #expect(waveformLoaded)
                #expect(WaveformCache.shared.cachedWaveform(for: orphanURL) != nil)

                // Uncached in-flight orphan + RAM-only orphan to exercise mid-flight download fencing
                // and in-memory eviction alongside on-disk + WaveformCache cleanup.
                let inFlightOrphanPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                let inFlightOrphanSealed = try EncryptedRemoteMedia.seal(plaintext: inFlightOrphanPlain)
                let inFlightOrphanDesc = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(inFlightOrphanSealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(inFlightOrphanSealed.keyData),
                    h: inFlightOrphanSealed.cipherSha256Hex,
                    p: inFlightOrphanSealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "in-flight-orphan.jpg",
                    s: inFlightOrphanPlain.count
                )
                let ramOrphanPlain = Data("ram-only-orphan-\(UUID().uuidString)".utf8)
                let ramOrphanSealed = try EncryptedRemoteMedia.seal(plaintext: ramOrphanPlain)
                let ramOrphanDesc = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://blossom.primal.net/\(ramOrphanSealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(ramOrphanSealed.keyData),
                    h: ramOrphanSealed.cipherSha256Hex,
                    p: ramOrphanSealed.plainSha256Hex,
                    m: "audio/wav",
                    n: "ram-orphan.wav",
                    s: ramOrphanPlain.count
                )
                _ = BlossomMediaService.precacheDecryptedFile(
                    plaintext: ramOrphanPlain,
                    descriptor: ramOrphanDesc,
                    defaults: defaults,
                    allowDiskCache: false
                )
                defer { BlossomMediaService.removeCachedDecryptedFile(for: ramOrphanDesc) }
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: ramOrphanDesc) == ramOrphanPlain)

                // Pruning mid-flight must fence an orphan download while letting a retained download complete.
                let orphanService = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            BlossomMediaService.pruneEncryptedRemoteMediaCache(
                                retaining: [keptDesc]
                            )
                            return (inFlightOrphanSealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                await #expect(throws: CancellationError.self) {
                    _ = try await orphanService.downloadAndDecryptData(inFlightOrphanDesc, allowDiskCache: true)
                }

                #expect(FileManager.default.fileExists(atPath: keptURL.path))
                #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
                #expect(WaveformCache.shared.cachedWaveform(for: orphanURL) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: inFlightOrphanDesc) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: inFlightOrphanDesc) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: ramOrphanDesc) == nil)

                // A retained hash download still succeeds when unrelated v2 and legacy orphans are pruned concurrently.
                try FileManager.default.removeItem(at: keptURL)
                let extraOrphanV2URL = isolatedDir.appendingPathComponent(
                    "\(BlossomMediaService.decryptedCacheFilenamePrefix)\(String(repeating: "a", count: 64)).jpg"
                )
                let legacyOrphanURL = isolatedDir.appendingPathComponent("\(String(repeating: "b", count: 64)).jpg")
                try keptPlain.write(to: extraOrphanV2URL, options: .atomic)
                try keptPlain.write(to: legacyOrphanURL, options: .atomic)
                let retainedService = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            BlossomMediaService.pruneEncryptedRemoteMediaCache(
                                retaining: [keptDesc]
                            )
                            return (keptSealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                let downloaded = try await retainedService.downloadAndDecryptData(keptDesc, allowDiskCache: true)
                #expect(downloaded.plaintext == keptPlain)
                #expect(downloaded.cachedFileURL != nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: keptDesc) != nil)
                #expect(!FileManager.default.fileExists(atPath: extraOrphanV2URL.path))
                #expect(!FileManager.default.fileExists(atPath: legacyOrphanURL.path))

                // An extension-colliding descriptor (same cache key, different extension) must be fenced independently
                // without invalidating a surviving file or in-flight download under the kept extension.
                let collidingPNGDesc = EncryptedRemoteMediaDescriptor(
                    v: keptDesc.v,
                    u: keptDesc.u,
                    k: keptDesc.k,
                    h: keptDesc.h,
                    p: keptDesc.p,
                    m: "image/png",
                    n: "kept.png",
                    s: keptDesc.s
                )
                let collidingFileName = try #require(BlossomMediaService.decryptedCacheFileName(for: collidingPNGDesc))
                let collidingURL = isolatedDir.appendingPathComponent(collidingFileName)
                defer { BlossomMediaService.removeCachedDecryptedFile(for: collidingPNGDesc) }

                let collidingService = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            BlossomMediaService.removeCachedDecryptedFileOnly(for: collidingPNGDesc)
                            return (keptSealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                await #expect(throws: CancellationError.self) {
                    _ = try await collidingService.downloadAndDecryptData(collidingPNGDesc, allowDiskCache: true)
                }
                #expect(!FileManager.default.fileExists(atPath: collidingURL.path))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: keptDesc) != nil)

                try FileManager.default.removeItem(at: keptURL)
                let keptWhileCollidingRemoved = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            BlossomMediaService.removeCachedDecryptedFileOnly(for: collidingPNGDesc)
                            return (keptSealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )
                let keptAfterCollision = try await keptWhileCollidingRemoved.downloadAndDecryptData(keptDesc, allowDiskCache: true)
                #expect(keptAfterCollision.plaintext == keptPlain)
                #expect(keptAfterCollision.cachedFileURL != nil)
            }
        }
    }

    @Test @MainActor func classicGroupVoiceNoteIsNotMistakenForLiveBurst() {
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_20261129_201500_ABCDEF.m4a") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_0102030405060708.m4a") != nil)
    }

    @Test @MainActor func reactionSummaryCacheResolvesArchivedEchoReactionsIncrementally() {
        let senderPeer = PeerID(str: "0102030405060708")
        let ts = Date(timeIntervalSince1970: 1_730_000_200.500)
        let archivedEcho = BitchatMessage(
            id: "echo-local-9999",
            sender: "alice",
            content: "archived mesh note",
            timestamp: ts,
            isRelay: false,
            senderPeerID: senderPeer
        )

        let cache = MessageReactionSummaryCache()
        // Initial rebuild with just the archived echo
        let initial = cache.summary(
            contextKey: "mesh",
            messages: [archivedEcho],
            isCurrentUser: { _ in false }
        )
        #expect(initial.reactionsByMessageID[archivedEcho.id] == nil)

        // Incremental tail append of a reaction using derived reactionTargetID
        let targetID = MessageInteractionCodec.reactionTargetID(for: archivedEcho)
        let reactionMsg = BitchatMessage(
            id: UUID().uuidString,
            sender: "bob",
            content: MessageInteractionCodec.encodeReaction(emoji: "🔥", toMessageID: targetID),
            timestamp: ts.addingTimeInterval(3),
            isRelay: false,
            senderPeerID: PeerID(str: "1122334455667788")
        )
        let updated = cache.summary(
            contextKey: "mesh",
            messages: [archivedEcho, reactionMsg],
            isCurrentUser: { _ in false }
        )
        #expect(updated.consumedControlMessageIDs.contains(reactionMsg.id))
        #expect(updated.reactionsByMessageID[archivedEcho.id]?.first?.emoji == "🔥")
    }

    @Test @MainActor func removeCachedDecryptedFileDeletesPlaintextFromDisk() throws {
        let plaintext = Data("decrypted-dm-photo-bytes-clear-test".utf8)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "clear-test.jpg",
            s: plaintext.count
        )
        let suite = "ProductPolishTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
        }

        let cachedURL = try #require(
            BlossomMediaService.precacheDecryptedFile(
                plaintext: plaintext,
                descriptor: descriptor,
                defaults: defaults
            )
        )
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))
        #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) != nil)

        BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
        #expect(!FileManager.default.fileExists(atPath: cachedURL.path))
        #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
    }

    // MARK: - Universal Links

    @Test func friendInviteSharesUniversalHTTPSLinkAndParsesWWWHost() throws {
        let nostrIdentity = try NostrIdentity.generate()
        let noisePub = Data(repeating: 0x11, count: 32)
        let signPub = Data(repeating: 0x22, count: 32)

        let invite = try #require(
            FriendInvite.makeSigned(
                nickname: "jack",
                noisePublicKey: noisePub,
                signingPublicKey: signPub,
                nostrIdentity: nostrIdentity
            )
        )

        #expect(invite.sharePayloadText.contains("https://bitchat.free/invite#"))
        #expect(!invite.sharePayloadText.contains("https://bitchat.free/invite?"))
        let universal = try #require(invite.universalURL)
        #expect(universal.query == nil)
        #expect(universal.fragment != nil)
        #expect(FriendInvite.parse(url: universal) == invite)

        let wwwString = universal.absoluteString.replacingOccurrences(
            of: "https://bitchat.free/",
            with: "https://www.bitchat.free/"
        )
        let wwwURL = try #require(URL(string: wwwString))
        #expect(FriendInvite.parse(url: wwwURL) == invite)
    }
}
