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

@Suite("Blossom Encrypted Media Service Tests", .serialized)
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
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-enc-roundtrip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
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
                    now: { Date() }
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
            try await SharedStateTestGate.shared.withSharedAccess {
                let localURL = try await service.downloadAndDecryptBlob(descriptor)
                #expect(try Data(contentsOf: localURL) == plaintext)
                #expect(requestCount.withLock { $0 } == 2)

                // Second download hits disk cache without a network request.
                let cachedURL = try await service.downloadAndDecryptBlob(descriptor)
                #expect(cachedURL == localURL)
                #expect(requestCount.withLock { $0 } == 2)
            }
        }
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
            now: { Date() }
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
                now: { Date() }
            )
        )
        panicServiceRef = panicService
        await SharedStateTestGate.shared.withExclusiveAccess {
            do {
                _ = try await panicService.uploadEncryptedBlob(plaintext: Data("panic".utf8), mimeType: "audio/mp4", fileName: "p.m4a", senderIdentity: sender)
                Issue.record("Expected CancellationError after resetForPanic during upload")
            } catch is CancellationError {
                // Expected
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("downloadAndDecryptBlob validates images, rejects corrupt image payloads, and enforces cache invalidation")
    func downloadAndDecryptBlobImageValidationAndInvalidation() async throws {
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-enc-validation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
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
                    now: { Date() }
                )
            )
            let pngURL = try await SharedStateTestGate.shared.withSharedAccess {
                try await okService.downloadAndDecryptBlob(pngDesc)
            }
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
                    now: { Date() }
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
                    now: { Date() }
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

    @Test("uploadEncryptedBlob uses octet-stream-capable defaults, fails over on HTTP 415, and respects explicit custom server overrides")
    func encryptedUploadDefaultServerFailoverAndCustomServerIsolation() async throws {
        let sender = try NostrIdentity.generate()
        let plaintext = Data("voice-note-failover-\(UUID().uuidString)".utf8)

        // 1. No custom server configured: never hits blossom.primal.net, fails over past HTTP 415.
        let defaultSuite = "blossom-enc-defaults-\(UUID().uuidString)"
        let defaultDefaults = UserDefaults(suiteName: defaultSuite)!
        defer { defaultDefaults.removePersistentDomain(forName: defaultSuite) }

        let attemptedURLs = Box<[String]>([])
        let failoverService = BlossomMediaService(
            defaults: defaultDefaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { request, _ in
                    let urlString = request.url?.absoluteString ?? ""
                    let attempt = attemptedURLs.withLock { list -> Int in
                        list.append(urlString)
                        return list.count
                    }
                    if attempt == 1 {
                        return (Data("unsupported media type application/octet-stream".utf8), 415)
                    }
                    let body = try #require(request.httpBody)
                    let hash = Data(SHA256.hash(data: body)).hexEncodedString()
                    let host = request.url?.host ?? "blossom.example.com"
                    let resp = #"{"url":"https://\#(host)/\#(hash).bin","sha256":"\#(hash)"}"#
                    return (Data(resp.utf8), 201)
                },
                now: { Date() }
            )
        )

        let descriptor = try await failoverService.uploadEncryptedBlob(
            plaintext: plaintext,
            mimeType: "audio/mp4",
            fileName: "voice.m4a",
            senderIdentity: sender
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: descriptor) }

        let urls = attemptedURLs.withLock { $0 }
        #expect(urls.count == 2)
        #expect(urls.allSatisfy { !$0.contains("blossom.primal.net") })
        #expect(urls[0] == "\(BlossomMediaService.defaultEncryptedBlobServerURLStrings[0])/upload")
        #expect(urls[1] == "\(BlossomMediaService.defaultEncryptedBlobServerURLStrings[1])/upload")
        #expect(descriptor.u.hasPrefix(BlossomMediaService.defaultEncryptedBlobServerURLStrings[1]))

        // 2. Explicit custom server configured: never leaks to third-party defaults on HTTP 415.
        let customSuite = "blossom-enc-custom-\(UUID().uuidString)"
        let customDefaults = UserDefaults(suiteName: customSuite)!
        defer { customDefaults.removePersistentDomain(forName: customSuite) }
        customDefaults.set("https://selfhosted.example.com", forKey: BlossomMediaService.serverURLKey)

        let customAttempts = Box<[String]>([])
        let customService = BlossomMediaService(
            defaults: customDefaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { request, _ in
                    customAttempts.withLock { $0.append(request.url?.absoluteString ?? "") }
                    return (Data(), 415)
                },
                now: { Date() }
            )
        )
        await #expect(throws: BlossomMediaError.uploadFailed(415)) {
            _ = try await customService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice.m4a",
                senderIdentity: sender
            )
        }
        #expect(customAttempts.withLock { $0 } == ["https://selfhosted.example.com/upload"])

        // 3. Panic wipe mid-failover aborts immediately without trying remaining fallback servers.
        let panicAttempts = Box<Int>(0)
        var panicServiceRef: BlossomMediaService?
        let panicService = BlossomMediaService(
            defaults: defaultDefaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in
                    panicAttempts.withLock { $0 += 1 }
                    await MainActor.run { panicServiceRef?.resetForPanic() }
                    return (Data(), 503)
                },
                now: { Date() }
            )
        )
        panicServiceRef = panicService
        await SharedStateTestGate.shared.withExclusiveAccess {
            do {
                _ = try await panicService.uploadEncryptedBlob(
                    plaintext: plaintext,
                    mimeType: "audio/mp4",
                    fileName: "voice.m4a",
                    senderIdentity: sender
                )
                Issue.record("Expected CancellationError after resetForPanic during failover")
            } catch is CancellationError {
                // Expected
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(panicAttempts.withLock { $0 } == 1)
    }

    @Test("downloadAndDecryptBlob fails with diskCacheDisabled before any Tor wait or network request")
    func downloadAndDecryptBlobFailsBeforeNetworkWhenDiskCacheDisabled() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-pre-net-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let plaintext = Data("stealth-no-network-payload".utf8)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice.m4a",
                    s: plaintext.count
                )

                let suite = "blossom-pre-net-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }

                let torWaitCalls = Box<Int>(0)
                let networkCalls = Box<Int>(0)
                let service = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: {
                            torWaitCalls.withLock { $0 += 1 }
                            return true
                        },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            networkCalls.withLock { $0 += 1 }
                            return (sealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )

                // 1. Everyday mode with explicit allowDiskCache: false (e.g. .ephemeral chat).
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                await #expect(throws: BlossomMediaError.diskCacheDisabled) {
                    _ = try await service.downloadAndDecryptBlob(descriptor, allowDiskCache: false)
                }
                #expect(torWaitCalls.withLock { $0 } == 0)
                #expect(networkCalls.withLock { $0 } == 0)

                // 2. Stealth mode with default allowDiskCache: true must also fail before network I/O.
                PrivacyModeSettings.setMode(.stealth, in: defaults)
                await #expect(throws: BlossomMediaError.diskCacheDisabled) {
                    _ = try await service.downloadAndDecryptBlob(descriptor)
                }
                #expect(torWaitCalls.withLock { $0 } == 0)
                #expect(networkCalls.withLock { $0 } == 0)
            }
        }
    }

    @Test("decrypted disk and RAM caches bind (h, p, k) via SHA-256 and reject forged descriptors")
    func decryptedCacheKeyRejectsForgedDescriptorsAndHidesRawKey() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-cache-key-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let plaintext = Data("confidential-shared-plaintext-payload".utf8)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let genuine = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "photo.jpg",
                    s: plaintext.count
                )
                let wrongKey = Base64URLCoding.encode(Data(repeating: 0x42, count: 32))
                let wrongCipherHash = String(repeating: "f", count: 64)

                // Forged descriptor with matching p but wrong h and k.
                let forgedSameP = EncryptedRemoteMediaDescriptor(
                    v: 1, u: "https://evil.example/\(wrongCipherHash).bin",
                    k: wrongKey, h: wrongCipherHash, p: genuine.p,
                    m: "image/jpeg", n: "photo.jpg", s: plaintext.count
                )
                // Forged descriptor with matching h and p but wrong k.
                let forgedSameHPWrongK = EncryptedRemoteMediaDescriptor(
                    v: 1, u: genuine.u,
                    k: wrongKey, h: genuine.h, p: genuine.p,
                    m: "image/jpeg", n: "photo.jpg", s: plaintext.count
                )
                // Forged descriptor with matching p and k but wrong h.
                let forgedSamePKWrongH = EncryptedRemoteMediaDescriptor(
                    v: 1, u: "https://evil.example/\(wrongCipherHash).bin",
                    k: genuine.k, h: wrongCipherHash, p: genuine.p,
                    m: "image/jpeg", n: "photo.jpg", s: plaintext.count
                )

                let suite = "blossom-cache-key-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                // 1. Disk cache lookup & filename privacy.
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                let cachedURL = try #require(
                    BlossomMediaService.precacheDecryptedFile(
                        plaintext: plaintext,
                        descriptor: genuine,
                        defaults: defaults,
                        allowDiskCache: true
                    )
                )
                #expect(cachedURL.lastPathComponent.hasPrefix(BlossomMediaService.decryptedCacheFilenamePrefix))
                #expect(!cachedURL.lastPathComponent.contains(genuine.k))
                #expect(!cachedURL.lastPathComponent.contains(genuine.p))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: genuine) == cachedURL)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: forgedSameP) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: forgedSameHPWrongK) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: forgedSamePKWrongH) == nil)

                // 2. Ephemeral RAM cache lookup.
                _ = BlossomMediaService.precacheDecryptedFile(
                    plaintext: plaintext,
                    descriptor: genuine,
                    defaults: defaults,
                    allowDiskCache: false
                )
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: genuine) == plaintext)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: forgedSameP) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: forgedSameHPWrongK) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: forgedSamePKWrongH) == nil)
            }
        }
    }

    @Test("removeCachedDecryptedFile deletes both v2-prefixed and legacy <p>.<ext> cache files")
    func removeCachedDecryptedFileDeletesBothV2AndLegacyFiles() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-remove-legacy-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let plaintext = Data("remove-both-v2-and-legacy".utf8)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice.m4a",
                    s: plaintext.count
                )

                let suite = "blossom-remove-legacy-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)

                // Precache writes the v2- file and marks the one-time upgrade sweep done for this scope.
                let v2URL = try #require(
                    BlossomMediaService.precacheDecryptedFile(
                        plaintext: plaintext,
                        descriptor: descriptor,
                        defaults: defaults,
                        allowDiskCache: true
                    )
                )
                #expect(v2URL.lastPathComponent.hasPrefix(BlossomMediaService.decryptedCacheFilenamePrefix))

                // Plant a pre-upgrade legacy <p>.<ext> file alongside the v2- file.
                let legacyURL = isolatedCache.appendingPathComponent("\(descriptor.p.lowercased()).\(descriptor.safeFileExtension)")
                try plaintext.write(to: legacyURL)
                #expect(FileManager.default.fileExists(atPath: v2URL.path))
                #expect(FileManager.default.fileExists(atPath: legacyURL.path))

                BlossomMediaService.removeCachedDecryptedFile(for: descriptor)

                #expect(!FileManager.default.fileExists(atPath: v2URL.path))
                #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
            }
        }
    }

    @Test("media stays in memory until the chat timers are loaded")
    func mediaStaysInMemoryUntilChatTimersAreLoaded() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-timer-load-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("private-chats.sealed")
        let keychain = MockKeychain()
        let peer = PeerID(str: String(repeating: "ab", count: 32))

        func makeStore(readData: (@Sendable (URL) throws -> Data)? = nil) -> EncryptedHistoryStore {
            EncryptedHistoryStore(
                keychain: keychain,
                persistsToDisk: true,
                fileURL: fileURL,
                persistenceEnabledProvider: { true },
                notificationCenter: NotificationCenter(),
                readData: readData
            )
        }
        let writer = makeStore()
        writer.setTimer(.hours24, for: peer)
        writer.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)

        // Still loading: every timer reads `.off`.
        let loading = makeStore()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            loading.loadAsync { _ in done.resume() }
            #expect(loading.requiresMemoryOnlyMedia(for: peer))
        }
        #expect(!loading.requiresMemoryOnlyMedia(for: peer))

        // The file cannot be read, for example while the device is locked.
        let locked = makeStore(readData: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        })
        #expect(locked.load() == nil)
        #expect(locked.requiresMemoryOnlyMedia(for: peer))
    }

    @Test("upgrade sweep runs again after a legacy file could not be deleted")
    func upgradeSweepRetriesAfterAFailedDelete() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-sweep-retry-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: isolatedCache, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: isolatedCache.path)
                try? FileManager.default.removeItem(at: isolatedCache)
            }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                defer { BlossomMediaService.clearEncryptedRemoteMediaCache() }
                let legacy = isolatedCache.appendingPathComponent("\(String(repeating: "b", count: 64)).jpg")
                try Data("legacy".utf8).write(to: legacy)

                // A read-only folder makes the delete fail.
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: isolatedCache.path)
                BlossomMediaService.purgeLegacyDecryptedCacheFilesIfNeeded()
                #expect(FileManager.default.fileExists(atPath: legacy.path))

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: isolatedCache.path)
                BlossomMediaService.purgeLegacyDecryptedCacheFilesIfNeeded()
                #expect(!FileManager.default.fileExists(atPath: legacy.path))
            }
        }
    }

    @Test("upgrade sweep and pruneDecryptedCache purge pre-upgrade legacy files while keeping valid v2- files")
    func upgradeSweepAndPrunePurgeLegacyFilesWhileKeepingValidV2Files() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-legacy-sweep-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }
            try FileManager.default.createDirectory(at: isolatedCache, withIntermediateDirectories: true)

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let keepPlaintext = Data("keep-v2-attachment".utf8)
                let dropPlaintext = Data("drop-v2-attachment".utf8)
                let keepSealed = try EncryptedRemoteMedia.seal(plaintext: keepPlaintext)
                let dropSealed = try EncryptedRemoteMedia.seal(plaintext: dropPlaintext)

                let keepDesc = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(keepSealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(keepSealed.keyData),
                    h: keepSealed.cipherSha256Hex,
                    p: keepSealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "keep.jpg",
                    s: keepPlaintext.count
                )
                let dropDesc = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(dropSealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(dropSealed.keyData),
                    h: dropSealed.cipherSha256Hex,
                    p: dropSealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "drop.m4a",
                    s: dropPlaintext.count
                )
                let keepKey = try #require(BlossomMediaService.decryptedCacheKey(for: keepDesc))
                let dropKey = try #require(BlossomMediaService.decryptedCacheKey(for: dropDesc))

                let legacyPhotoURL = isolatedCache.appendingPathComponent("\(keepDesc.p.lowercased()).jpg")
                let legacyVoiceURL = isolatedCache.appendingPathComponent("\(dropDesc.p.lowercased()).m4a")
                let keepV2URL = isolatedCache.appendingPathComponent("\(BlossomMediaService.decryptedCacheFilenamePrefix)\(keepKey).jpg")
                let dropV2URL = isolatedCache.appendingPathComponent("\(BlossomMediaService.decryptedCacheFilenamePrefix)\(dropKey).m4a")

                try keepPlaintext.write(to: legacyPhotoURL)
                try dropPlaintext.write(to: legacyVoiceURL)
                try keepPlaintext.write(to: keepV2URL)
                try dropPlaintext.write(to: dropV2URL)

                let suite = "blossom-legacy-sweep-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                // 1. Constructing BlossomMediaService runs the one-time upgrade sweep immediately,
                //    deleting legacy <p>.<ext> files while keeping v2- files intact.
                _ = BlossomMediaService(defaults: defaults)
                #expect(!FileManager.default.fileExists(atPath: legacyPhotoURL.path))
                #expect(!FileManager.default.fileExists(atPath: legacyVoiceURL.path))
                #expect(FileManager.default.fileExists(atPath: keepV2URL.path))
                #expect(FileManager.default.fileExists(atPath: dropV2URL.path))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) == keepV2URL)

                // 2. pruneDecryptedCache(retaining:) also removes any stray non-v2- legacy file
                //    and any unretained v2- file while retaining surviving v2- files.
                let strayLegacyURL = isolatedCache.appendingPathComponent("\(String(repeating: "a", count: 64)).png")
                try Data("stray".utf8).write(to: strayLegacyURL)
                #expect(FileManager.default.fileExists(atPath: strayLegacyURL.path))

                BlossomMediaService.pruneDecryptedCache(retaining: [keepKey])
                #expect(!FileManager.default.fileExists(atPath: strayLegacyURL.path))
                #expect(!FileManager.default.fileExists(atPath: dropV2URL.path))
                #expect(FileManager.default.fileExists(atPath: keepV2URL.path))
            }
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
