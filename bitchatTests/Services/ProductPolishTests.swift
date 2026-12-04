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
                                serviceRef?.resetForPanic()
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
                                serviceRef?.invalidateAndClearEncryptedRemoteMediaCache()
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

        #expect(invite.sharePayloadText.contains("https://bitchat.free/invite?"))
        let universal = try #require(invite.universalURL)
        #expect(FriendInvite.parse(url: universal) == invite)

        let wwwString = universal.absoluteString.replacingOccurrences(
            of: "https://bitchat.free/",
            with: "https://www.bitchat.free/"
        )
        let wwwURL = try #require(URL(string: wwwString))
        #expect(FriendInvite.parse(url: wwwURL) == invite)
    }
}
