//
// BlossomEncryptedMediaServiceTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("Blossom Encrypted Media Service Tests")
@MainActor
struct BlossomEncryptedMediaServiceTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let name = "blossom-enc-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.set("https://blossom.example.com", forKey: BlossomMediaService.serverURLKey)
        return (defaults, name)
    }

    private func makeMinimalValidPNG() -> Data {
        // 1x1 transparent PNG
        Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82
        ])
    }

    @Test("uploadEncryptedBlob seals locally, attaches BUD-02 auth, sanitizes filename, and round-trips through downloadAndDecryptBlob")
    func encryptedUploadAndDownloadRoundTripAndCacheHit() async throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sender = try NostrIdentity.generate()
        let plaintext = Data("secret-voice-note-\(UUID().uuidString)".utf8)
        let uploadedCiphertext = Box<Data?>(nil)
        let requestCount = Box<Int>(0)

        let service = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { request, _ in
                    requestCount.withLock { $0 += 1 }
                    if request.httpMethod == "PUT" {
                        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
                        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                        #expect(auth.hasPrefix("Nostr "))
                        let body = try #require(request.httpBody)
                        #expect(body != plaintext)
                        uploadedCiphertext.withLock { $0 = body }
                        let hash = Data(SHA256.hash(data: body)).hexEncodedString()
                        let resp = #"{"url":"https://cdn.example.com/\#(hash).bin","sha256":"\#(hash)"}"#
                        return (Data(resp.utf8), 200)
                    } else {
                        #expect(request.httpMethod == "GET")
                        let cipher = try #require(uploadedCiphertext.withLock { $0 })
                        return (cipher, 200)
                    }
                },
                now: Date.init
            )
        )

        let descriptor = try await service.uploadEncryptedBlob(
            plaintext: plaintext,
            mimeType: "audio/mp4",
            fileName: "../../evil/voice.m4a",
            senderIdentity: sender
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: descriptor) }

        #expect(descriptor.n == "voice.m4a")
        #expect(descriptor.s == plaintext.count)
        #expect(descriptor.u.hasPrefix("https://cdn.example.com/"))

        // First download hits network, verifies hashes, decrypts, and caches locally.
        let localURL = try await service.downloadAndDecryptBlob(descriptor)
        #expect(try Data(contentsOf: localURL) == plaintext)
        #expect(requestCount.withLock { $0 } == 2)

        // Second download hits disk cache without a network request.
        let cachedURL = try await service.downloadAndDecryptBlob(descriptor)
        #expect(cachedURL == localURL)
        #expect(requestCount.withLock { $0 } == 2)
    }

    @Test("uploadEncryptedBlob enforces size bounds, network/Tor gates, response validation, and panic cancellation")
    func uploadEncryptedBlobErrorAndPanicPaths() async throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sender = try NostrIdentity.generate()

        let baseDeps = BlossomMediaDependencies(
            awaitTorReady: { true },
            isNetworkActivationAllowed: { true },
            performRequest: { _, _ in (Data(), 200) },
            now: Date.init
        )

        // Empty payload -> .payloadTooLarge
        let service = BlossomMediaService(defaults: defaults, dependencies: baseDeps)
        await #expect(throws: BlossomMediaError.payloadTooLarge) {
            _ = try await service.uploadEncryptedBlob(plaintext: Data(), mimeType: "audio/mp4", fileName: "a.m4a", senderIdentity: sender)
        }

        // Network disabled -> .networkDisabled
        var netOffDeps = baseDeps
        netOffDeps.isNetworkActivationAllowed = { false }
        let netOffService = BlossomMediaService(defaults: defaults, dependencies: netOffDeps)
        await #expect(throws: BlossomMediaError.networkDisabled) {
            _ = try await netOffService.uploadEncryptedBlob(plaintext: Data("hi".utf8), mimeType: "audio/mp4", fileName: "a.m4a", senderIdentity: sender)
        }

        // Tor not ready -> .torNotReady
        var torOffDeps = baseDeps
        torOffDeps.awaitTorReady = { false }
        let torOffService = BlossomMediaService(defaults: defaults, dependencies: torOffDeps)
        await #expect(throws: BlossomMediaError.torNotReady) {
            _ = try await torOffService.uploadEncryptedBlob(plaintext: Data("hi".utf8), mimeType: "audio/mp4", fileName: "a.m4a", senderIdentity: sender)
        }

        // HTTP 503 -> .uploadFailed(503)
        var failDeps = baseDeps
        failDeps.performRequest = { _, _ in (Data(), 503) }
        let failService = BlossomMediaService(defaults: defaults, dependencies: failDeps)
        await #expect(throws: BlossomMediaError.uploadFailed(503)) {
            _ = try await failService.uploadEncryptedBlob(plaintext: Data("hi".utf8), mimeType: "audio/mp4", fileName: "a.m4a", senderIdentity: sender)
        }

        // Hash mismatch in server JSON -> .hashMismatch
        var hashMismatchDeps = baseDeps
        hashMismatchDeps.performRequest = { _, _ in
            let resp = #"{"url":"https://cdn.example.com/blob","sha256":"\#(String(repeating: "0", count: 64))"}"#
            return (Data(resp.utf8), 200)
        }
        let hashMismatchService = BlossomMediaService(defaults: defaults, dependencies: hashMismatchDeps)
        await #expect(throws: BlossomMediaError.hashMismatch) {
            _ = try await hashMismatchService.uploadEncryptedBlob(plaintext: Data("hi".utf8), mimeType: "audio/mp4", fileName: "a.m4a", senderIdentity: sender)
        }

        // Non-HTTPS URL returned -> .invalidResponse
        var httpURLDeps = baseDeps
        httpURLDeps.performRequest = { _, _ in
            (Data(#"{"url":"http://insecure.example.com/blob"}"#.utf8), 200)
        }
        let httpURLService = BlossomMediaService(defaults: defaults, dependencies: httpURLDeps)
        await #expect(throws: BlossomMediaError.invalidResponse) {
            _ = try await httpURLService.uploadEncryptedBlob(plaintext: Data("hi".utf8), mimeType: "audio/mp4", fileName: "a.m4a", senderIdentity: sender)
        }

        // Panic reset mid-upload cancels instead of returning descriptor.
        var panicServiceRef: BlossomMediaService?
        let panicService = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { req, _ in
                    await MainActor.run { panicServiceRef?.resetForPanic() }
                    let hash = Data(SHA256.hash(data: req.httpBody ?? Data())).hexEncodedString()
                    return (Data(#"{"url":"https://cdn.example.com/x","sha256":"\#(hash)"}"#.utf8), 200)
                },
                now: Date.init
            )
        )
        panicServiceRef = panicService
        do {
            _ = try await panicService.uploadEncryptedBlob(plaintext: Data("panic".utf8), mimeType: "audio/mp4", fileName: "p.m4a", senderIdentity: sender)
            Issue.record("Expected CancellationError after resetForPanic during upload")
        } catch is CancellationError {
            // Expected
        }
    }

    @Test("downloadAndDecryptBlob validates images, rejects corrupt image payloads, and enforces cache invalidation")
    func downloadAndDecryptBlobImageValidationAndInvalidation() async throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Valid PNG image succeeds.
        let png = makeMinimalValidPNG()
        let sealedPNG = try EncryptedRemoteMedia.seal(plaintext: png)
        let pngDesc = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://cdn.example.com/ok.png",
            k: Base64URLCoding.encode(sealedPNG.keyData),
            h: sealedPNG.cipherSha256Hex,
            p: sealedPNG.plainSha256Hex,
            m: "image/png",
            n: "ok.png",
            s: png.count
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: pngDesc) }

        let okService = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in (sealedPNG.ciphertext, 200) },
                now: Date.init
            )
        )
        let pngURL = try await okService.downloadAndDecryptBlob(pngDesc)
        #expect(try Data(contentsOf: pngURL) == png)

        // 2. Non-image bytes disguised as image/png -> .invalidImage.
        let bogus = Data("not-actually-a-png-\(UUID().uuidString)".utf8)
        let sealedBogus = try EncryptedRemoteMedia.seal(plaintext: bogus)
        let bogusDesc = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://cdn.example.com/fake.png",
            k: Base64URLCoding.encode(sealedBogus.keyData),
            h: sealedBogus.cipherSha256Hex,
            p: sealedBogus.plainSha256Hex,
            m: "image/png",
            n: "fake.png",
            s: bogus.count
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: bogusDesc) }

        let bogusService = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in (sealedBogus.ciphertext, 200) },
                now: Date.init
            )
        )
        await #expect(throws: BlossomMediaError.invalidImage) {
            _ = try await bogusService.downloadAndDecryptBlob(bogusDesc)
        }

        // 3. Invalidating cache mid-download aborts with CancellationError.
        let audioPlain = Data("audio-cancel-\(UUID().uuidString)".utf8)
        let sealedAudio = try EncryptedRemoteMedia.seal(plaintext: audioPlain)
        let audioDesc = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://cdn.example.com/cancel.m4a",
            k: Base64URLCoding.encode(sealedAudio.keyData),
            h: sealedAudio.cipherSha256Hex,
            p: sealedAudio.plainSha256Hex,
            m: "audio/mp4",
            n: "cancel.m4a",
            s: audioPlain.count
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: audioDesc) }

        var cancelServiceRef: BlossomMediaService?
        let cancelService = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in
                    await MainActor.run { cancelServiceRef?.invalidateEncryptedMediaCache(for: audioDesc) }
                    return (sealedAudio.ciphertext, 200)
                },
                now: Date.init
            )
        )
        cancelServiceRef = cancelService
        do {
            _ = try await cancelService.downloadAndDecryptBlob(audioDesc)
            Issue.record("Expected CancellationError after cache invalidation mid-download")
        } catch is CancellationError {
            // Expected
        }
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
