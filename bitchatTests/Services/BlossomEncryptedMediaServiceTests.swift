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
import Network
import os
import Testing
import Tor
@testable import bitchat

@Suite("Blossom Encrypted Media Service Tests", .serialized)
@MainActor
struct BlossomEncryptedMediaServiceTests {

    private func makeIsolatedDefaults(
        serverURL: String? = "https://blossom.example.com"
    ) throws -> (UserDefaults, String) {
        let name = "blossom-enc-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        if let serverURL {
            defaults.set(serverURL, forKey: BlossomMediaService.serverURLKey)
        }
        return (defaults, name)
    }

    private nonisolated static func decodeAuthEvent(from request: URLRequest) throws -> NostrEvent {
        let header = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(header.hasPrefix("Nostr "))
        let encoded = String(header.dropFirst("Nostr ".count))
        let jsonData = try #require(Data(base64Encoded: encoded))
        return try JSONDecoder().decode(NostrEvent.self, from: jsonData)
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
            let (defaults, suiteName) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let sender = try NostrIdentity.generate()
            let plaintext = try TestAudioFixtures.makeM4A()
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
                #if os(macOS)
                let rawOnDisk = try Data(contentsOf: localURL)
                #expect(rawOnDisk.starts(with: BlossomMediaService.macOSCacheMagic))
                #expect(rawOnDisk != plaintext)
                #expect(BlossomMediaService.readCachedDecryptedData(at: localURL) == plaintext)
                #else
                #expect(try Data(contentsOf: localURL) == plaintext)
                #endif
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
        let (defaults, suiteName) = try makeIsolatedDefaults()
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
        let panicServiceRef = Box<BlossomMediaService?>(nil)
        let panicService = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { req, _ in
                    let svc = panicServiceRef.withLock { $0 }
                    await MainActor.run { _ = svc?.resetForPanic() }
                    let hash = Data(SHA256.hash(data: req.httpBody ?? Data())).hexEncodedString()
                    return (Data(#"{"url":"https://cdn.example.com/x","sha256":"\#(hash)"}"#.utf8), 200)
                },
                now: { Date() }
            )
        )
        panicServiceRef.withLock { $0 = panicService }
        await SharedStateTestGate.shared.withExclusiveAccess {
            await #expect(throws: CancellationError.self) {
                _ = try await panicService.uploadEncryptedBlob(plaintext: Data("panic".utf8), mimeType: "audio/mp4", fileName: "p.m4a", senderIdentity: sender)
            }
        }
    }

    @Test("downloadAndDecryptBlob validates images, rejects corrupt image payloads, and enforces cache invalidation")
    func downloadAndDecryptBlobImageValidationAndInvalidation() async throws {
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-enc-validation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
            let (defaults, suiteName) = try makeIsolatedDefaults()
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
            #if os(macOS)
            let rawPNGOnDisk = try Data(contentsOf: pngURL)
            #expect(rawPNGOnDisk.starts(with: BlossomMediaService.macOSCacheMagic))
            #expect(rawPNGOnDisk != png)
            #expect(BlossomMediaService.readCachedDecryptedData(at: pngURL) == png)
            #else
            #expect(try Data(contentsOf: pngURL) == png)
            #endif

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

            let cancelServiceRef = Box<BlossomMediaService?>(nil)
            let cancelService = BlossomMediaService(
                defaults: defaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        let svc = cancelServiceRef.withLock { $0 }
                        await MainActor.run { svc?.invalidateEncryptedMediaCache(for: audioDesc) }
                        return (sealedAudio.ciphertext, 200)
                    },
                    now: { Date() }
                )
            )
            cancelServiceRef.withLock { $0 = cancelService }
            await #expect(throws: CancellationError.self) {
                _ = try await cancelService.downloadAndDecryptBlob(audioDesc)
            }
        }
    }

    @Test("uploadEncryptedBlob uses per-attempt throwaway auth keys on default servers, cools down failed hosts, and respects custom server overrides")
    func encryptedUploadDefaultServerFailoverAndCustomServerIsolation() async throws {
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-failover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
            let sender = try NostrIdentity.generate()
            let plaintext = Data("voice-note-failover-\(UUID().uuidString)".utf8)
            let pngData = makeMinimalValidPNG()
            let currentTime = Box<Date>(Date(timeIntervalSince1970: 1_700_000_000))
            let baseDeps = BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in (Data(), 200) },
                now: { currentTime.withLock { $0 } }
            )

            // 1. Default servers (including whitespace-only serverURLKey): never hits blossom.primal.net,
            //    signs each attempt with a valid throwaway Nostr key + fresh timestamp, and cools down host 0.
            let (defaultDefaults, defaultSuite) = try makeIsolatedDefaults(serverURL: "  \t\n ")
            defer { defaultDefaults.removePersistentDomain(forName: defaultSuite) }

            let primaryUploadURL = "\(BlossomMediaService.defaultEncryptedBlobServerURLStrings[0])/upload"
            let secondaryUploadURL = "\(BlossomMediaService.defaultEncryptedBlobServerURLStrings[1])/upload"
            let publicPrimaryUploadURL = "\(BlossomMediaService.defaultPublicMediaServerURLStrings[0])/upload"

            let failURLOnce = Box<Set<String>>([primaryUploadURL, publicPrimaryUploadURL])
            let attemptedURLs = Box<[String]>([])
            let attemptedAuthEvents = Box<[NostrEvent]>([])
            var failoverDeps = baseDeps
            failoverDeps.performRequest = { request, _ in
                let urlString = request.url?.absoluteString ?? ""
                let authEvent = try Self.decodeAuthEvent(from: request)
                attemptedAuthEvents.withLock { $0.append(authEvent) }
                attemptedURLs.withLock { $0.append(urlString) }

                let shouldFail = failURLOnce.withLock { $0.remove(urlString) != nil }
                if shouldFail {
                    currentTime.withLock { $0 = $0.addingTimeInterval(40) }
                    return (Data("unsupported media type".utf8), 415)
                }
                let body = try #require(request.httpBody)
                let hash = Data(SHA256.hash(data: body)).hexEncodedString()
                let host = request.url?.host ?? "blossom.example.com"
                let ext = request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg" ? "jpg" : "bin"
                let resp = #"{"url":"https://\#(host)/\#(hash).\#(ext)","sha256":"\#(hash)"}"#
                return (Data(resp.utf8), 201)
            }
            let failoverService = BlossomMediaService(defaults: defaultDefaults, dependencies: failoverDeps)

            let descriptor = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: descriptor) }

            let urls = attemptedURLs.withLock { $0 }
            let authEvents = attemptedAuthEvents.withLock { $0 }
            #expect(urls == [primaryUploadURL, secondaryUploadURL])
            #expect(descriptor.u.hasPrefix(BlossomMediaService.defaultEncryptedBlobServerURLStrings[1]))
            #expect(authEvents.count == 2)
            #expect(authEvents.allSatisfy {
                $0.kind == 24242
                    && $0.pubkey != sender.publicKeyHex
                    && $0.isValidSignature()
                    && $0.tags.contains(["t", "upload"])
                    && $0.tags.contains(["x", descriptor.h])
            })
            #expect(authEvents[0].pubkey != authEvents[1].pubkey)
            #expect(authEvents[1].created_at == authEvents[0].created_at + 40)

            // Follow-up upload 10s later (inside 300s cooldown) skips server[0] and hits server[1] directly.
            currentTime.withLock { $0 = $0.addingTimeInterval(10) }
            attemptedURLs.withLock { $0.removeAll() }
            let secondDescriptor = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice2.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: secondDescriptor) }
            #expect(attemptedURLs.withLock { $0 } == [secondaryUploadURL])

            // Per-(host, contentType) isolation: `nostr.download` is cooled down for
            // `application/octet-stream`, NOT for `image/jpeg`, so `uploadImage` failing over
            // from `blossom.primal.net` still uses `nostr.download`.
            attemptedURLs.withLock { $0.removeAll() }
            _ = try await failoverService.uploadImage(rawData: pngData, senderIdentity: sender)
            #expect(attemptedURLs.withLock { $0 } == [publicPrimaryUploadURL, primaryUploadURL])

            // `resetForPanic()` BEFORE 300s elapses wipes `failedHostCooldownUntil`, so server[0]
            // is immediately tried first again on encrypted uploads.
            currentTime.withLock { $0 = $0.addingTimeInterval(10) }
            await SharedStateTestGate.shared.withExclusiveAccess {
                failoverService.resetForPanic()
            }
            attemptedURLs.withLock { $0.removeAll() }
            let thirdDescriptor = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice3.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: thirdDescriptor) }
            #expect(attemptedURLs.withLock { $0 } == [primaryUploadURL])

            // Backward wall-clock jump (< 300s) clears host cooldown instead of extending it,
            // and natural 300s forward advance also expires cooldown.
            _ = failURLOnce.withLock { $0.insert(primaryUploadURL) }
            attemptedURLs.withLock { $0.removeAll() }
            let fourthDescriptor = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice4.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: fourthDescriptor) }
            #expect(attemptedURLs.withLock { $0 } == [primaryUploadURL, secondaryUploadURL])

            currentTime.withLock { $0 = $0.addingTimeInterval(-50) }
            attemptedURLs.withLock { $0.removeAll() }
            let fifthDescriptor = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice5.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: fifthDescriptor) }
            #expect(attemptedURLs.withLock { $0 } == [primaryUploadURL])

            _ = failURLOnce.withLock { $0.insert(primaryUploadURL) }
            _ = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice6.m4a",
                senderIdentity: sender
            )
            currentTime.withLock { $0 = $0.addingTimeInterval(BlossomMediaService.hostFailureCooldownSeconds) }
            attemptedURLs.withLock { $0.removeAll() }
            let sixthDescriptor = try await failoverService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice7.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: sixthDescriptor) }
            #expect(attemptedURLs.withLock { $0 } == [primaryUploadURL])

            // 2. Explicit custom server configured: retains `senderIdentity` and never leaks to third-party defaults;
            //    invalid or non-String serverURLKey values fail closed before issuing network requests.
            let (customDefaults, customSuite) = try makeIsolatedDefaults(serverURL: "https://selfhosted.example.com")
            defer { customDefaults.removePersistentDomain(forName: customSuite) }

            let customAttempts = Box<[String]>([])
            let customPubkeys = Box<[String]>([])
            var customDeps = baseDeps
            customDeps.performRequest = { request, _ in
                customAttempts.withLock { $0.append(request.url?.absoluteString ?? "") }
                let authEvent = try Self.decodeAuthEvent(from: request)
                customPubkeys.withLock { $0.append(authEvent.pubkey) }
                return (Data(), 415)
            }
            let customService = BlossomMediaService(defaults: customDefaults, dependencies: customDeps)
            await #expect(throws: BlossomMediaError.uploadFailed(415)) {
                _ = try await customService.uploadEncryptedBlob(
                    plaintext: plaintext,
                    mimeType: "audio/mp4",
                    fileName: "voice.m4a",
                    senderIdentity: sender
                )
            }
            #expect(customAttempts.withLock { $0 } == ["https://selfhosted.example.com/upload"])
            #expect(customPubkeys.withLock { $0 } == [sender.publicKeyHex])

            customAttempts.withLock { $0.removeAll() }
            customDefaults.set("http://insecure.example.com", forKey: BlossomMediaService.serverURLKey)
            await #expect(throws: BlossomMediaError.invalidServerURL) {
                _ = try await customService.uploadEncryptedBlob(
                    plaintext: plaintext,
                    mimeType: "audio/mp4",
                    fileName: "voice.m4a",
                    senderIdentity: sender
                )
            }
            customDefaults.set(12345, forKey: BlossomMediaService.serverURLKey)
            await #expect(throws: BlossomMediaError.invalidServerURL) {
                _ = try await customService.uploadEncryptedBlob(
                    plaintext: plaintext,
                    mimeType: "audio/mp4",
                    fileName: "voice.m4a",
                    senderIdentity: sender
                )
            }
            #expect(customAttempts.withLock { $0 }.isEmpty)

            // 3. Panic wipe or network-disable mid-failover aborts immediately without cooling down host 0
            //    or trying remaining fallback servers.
            let panicAttempts = Box<[String]>([])
            let shouldTriggerPanic = Box<Bool>(true)
            let panicServiceRef = Box<BlossomMediaService?>(nil)
            var panicDeps = baseDeps
            panicDeps.performRequest = { request, _ in
                panicAttempts.withLock { $0.append(request.url?.absoluteString ?? "") }
                if shouldTriggerPanic.withLock({ let v = $0; $0 = false; return v }) {
                    let svc = panicServiceRef.withLock { $0 }
                    await MainActor.run { _ = svc?.resetForPanic() }
                    return (Data(), 503)
                }
                let body = try #require(request.httpBody)
                let hash = Data(SHA256.hash(data: body)).hexEncodedString()
                let host = request.url?.host ?? "blossom.example.com"
                return (Data(#"{"url":"https://\#(host)/\#(hash).bin","sha256":"\#(hash)"}"#.utf8), 201)
            }
            let panicService = BlossomMediaService(defaults: defaultDefaults, dependencies: panicDeps)
            panicServiceRef.withLock { $0 = panicService }
            await SharedStateTestGate.shared.withExclusiveAccess {
                await #expect(throws: CancellationError.self) {
                    _ = try await panicService.uploadEncryptedBlob(
                        plaintext: plaintext,
                        mimeType: "audio/mp4",
                        fileName: "voice.m4a",
                        senderIdentity: sender
                    )
                }
            }
            #expect(panicAttempts.withLock { $0 } == [primaryUploadURL])

            panicAttempts.withLock { $0.removeAll() }
            let postPanicDescriptor = try await panicService.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice-post-panic.m4a",
                senderIdentity: sender
            )
            defer { BlossomMediaService.removeCachedDecryptedFile(for: postPanicDescriptor) }
            #expect(panicAttempts.withLock { $0 } == [primaryUploadURL])

            let netDisabledAttempts = Box<Int>(0)
            var netDisabledDeps = baseDeps
            netDisabledDeps.performRequest = { _, _ in
                netDisabledAttempts.withLock { $0 += 1 }
                throw BlossomMediaError.networkDisabled
            }
            let netDisabledService = BlossomMediaService(defaults: defaultDefaults, dependencies: netDisabledDeps)
            await #expect(throws: BlossomMediaError.networkDisabled) {
                _ = try await netDisabledService.uploadEncryptedBlob(
                    plaintext: plaintext,
                    mimeType: "audio/mp4",
                    fileName: "voice-netoff.m4a",
                    senderIdentity: sender
                )
            }
            #expect(netDisabledAttempts.withLock { $0 } == 1)
        }
    }

    @Test("uploadImage fails over across public media defaults with fresh auth headers and isolates custom server overrides")
    func publicImageUploadFailoverAndCustomServerIsolation() async throws {
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-public-failover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
            let sender = try NostrIdentity.generate()
            let pngData = makeMinimalValidPNG()
            let currentTime = Box<Date>(Date(timeIntervalSince1970: 1_700_010_000))
            let (defaultDefaults, defaultSuite) = try makeIsolatedDefaults(serverURL: nil)
            defer { defaultDefaults.removePersistentDomain(forName: defaultSuite) }

            let attemptedURLs = Box<[String]>([])
            let attemptedEvents = Box<[NostrEvent]>([])
            let service = BlossomMediaService(
                defaults: defaultDefaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { request, _ in
                        let authEvent = try Self.decodeAuthEvent(from: request)
                        attemptedEvents.withLock { $0.append(authEvent) }
                        let attempt = attemptedURLs.withLock { list -> Int in
                            list.append(request.url?.absoluteString ?? "")
                            return list.count
                        }
                        if attempt == 1 {
                            currentTime.withLock { $0 = $0.addingTimeInterval(15) }
                            return (Data(), 502)
                        }
                        let body = try #require(request.httpBody)
                        let hash = Data(SHA256.hash(data: body)).hexEncodedString()
                        let host = request.url?.host ?? "blossom.example.com"
                        return (Data(#"{"url":"https://\#(host)/\#(hash).jpg","sha256":"\#(hash)"}"#.utf8), 200)
                    },
                    now: { currentTime.withLock { $0 } }
                )
            )

            let attachment = try await service.uploadImage(rawData: pngData, senderIdentity: sender)
            #expect(attemptedURLs.withLock { $0 } == [
                "\(BlossomMediaService.defaultPublicMediaServerURLStrings[0])/upload",
                "\(BlossomMediaService.defaultPublicMediaServerURLStrings[1])/upload"
            ])
            #expect(attachment.url.absoluteString.hasPrefix(BlossomMediaService.defaultPublicMediaServerURLStrings[1]))
            let events = attemptedEvents.withLock { $0 }
            #expect(events.count == 2)
            #expect(events.allSatisfy { $0.pubkey == sender.publicKeyHex && $0.isValidSignature() })
            #expect(events[0].id != events[1].id)
            #expect(events[1].created_at == events[0].created_at + 15)

            let (customDefaults, customSuite) = try makeIsolatedDefaults(serverURL: "https://selfhosted-public.example.com")
            defer { customDefaults.removePersistentDomain(forName: customSuite) }
            let customAttempts = Box<[String]>([])
            let customPubkeys = Box<[String]>([])
            let customService = BlossomMediaService(
                defaults: customDefaults,
                dependencies: BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { request, _ in
                        customAttempts.withLock { $0.append(request.url?.absoluteString ?? "") }
                        let authEvent = try Self.decodeAuthEvent(from: request)
                        customPubkeys.withLock { $0.append(authEvent.pubkey) }
                        return (Data(), 503)
                    },
                    now: { currentTime.withLock { $0 } }
                )
            )
            await #expect(throws: BlossomMediaError.uploadFailed(503)) {
                _ = try await customService.uploadImage(rawData: pngData, senderIdentity: sender)
            }
            #expect(customAttempts.withLock { $0 } == ["https://selfhosted-public.example.com/upload"])
            #expect(customPubkeys.withLock { $0 } == [sender.publicKeyHex])
        }
    }

    @Test("uploadEncryptedBlob sends to the same server once more after a Tor session rebuild cancels the request")
    func encryptedUploadRetriesOnceAfterSessionRebuildCancel() async throws {
        let sender = try NostrIdentity.generate()
        let plaintext = Data("voice-note-rebuild-\(UUID().uuidString)".utf8)
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // `TorURLSession.rebuild()` cancels the first request; this task is not
        // cancelled. The app then stays in the background for 10 minutes, so
        // the retry needs a new auth event.
        let attempts = Box<[String]>([])
        let authEvents = Box<[NostrEvent]>([])
        let torWaits = Box<Int>(0)
        let clock = Box<Date>(Date(timeIntervalSince1970: 1_800_000_000))
        let service = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: {
                    let waits = torWaits.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if waits == 2 {
                        clock.withLock { $0 = $0.addingTimeInterval(600) }
                    }
                    return true
                },
                isNetworkActivationAllowed: { true },
                performRequest: { request, _ in
                    let authEvent = try Self.decodeAuthEvent(from: request)
                    authEvents.withLock { $0.append(authEvent) }
                    let attempt = attempts.withLock { list -> Int in
                        list.append(request.url?.absoluteString ?? "")
                        return list.count
                    }
                    if attempt == 1 {
                        throw URLError(.cancelled)
                    }
                    let body = try #require(request.httpBody)
                    let hash = Data(SHA256.hash(data: body)).hexEncodedString()
                    let resp = #"{"url":"https://blossom.example.com/\#(hash).bin","sha256":"\#(hash)"}"#
                    return (Data(resp.utf8), 201)
                },
                now: { clock.withLock { $0 } }
            )
        )

        let descriptor = try await service.uploadEncryptedBlob(
            plaintext: plaintext,
            mimeType: "audio/mp4",
            fileName: "voice.m4a",
            senderIdentity: sender
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: descriptor) }
        #expect(attempts.withLock { $0 } == [
            "https://blossom.example.com/upload",
            "https://blossom.example.com/upload"
        ])
        #expect(torWaits.withLock { $0 } == 2)
        let events = authEvents.withLock { $0 }
        try #require(events.count == 2)
        #expect(events[1].created_at == events[0].created_at + 600)

        // A second cancel in the same upload still ends it as cancelled.
        let cancelAttempts = Box<Int>(0)
        let alwaysCancelled = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in
                    cancelAttempts.withLock { $0 += 1 }
                    throw URLError(.cancelled)
                },
                now: { Date() }
            )
        )
        await #expect(throws: CancellationError.self) {
            _ = try await alwaysCancelled.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice.m4a",
                senderIdentity: sender
            )
        }
        #expect(cancelAttempts.withLock { $0 } == 2)

        // A task cancelled during the recovery Tor wait ends as cancelled,
        // not as `torNotReady`. `TorManager.awaitReady` returns false then.
        let waitCancelWaits = Box<Int>(0)
        let cancelledDuringWait = BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: {
                    let waits = waitCancelWaits.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    guard waits == 2 else { return true }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return false
                },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in throw URLError(.cancelled) },
                now: { Date() }
            )
        )
        // Its own task, so the cancel does not reach the test's task.
        let upload = Task {
            try await cancelledDuringWait.uploadEncryptedBlob(
                plaintext: plaintext,
                mimeType: "audio/mp4",
                fileName: "voice.m4a",
                senderIdentity: sender
            )
        }
        await #expect(throws: CancellationError.self) {
            _ = try await upload.value
        }
        #expect(waitCancelWaits.withLock { $0 } == 2)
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

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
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

    @Test("an outgoing send's cache claim is dropped by a wipe but survives a prune")
    func outgoingMediaCacheClaimIsDroppedByWipeButNotByPrune() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-outgoing-claim-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let suite = "blossom-outgoing-claim-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                let service = BlossomMediaService(defaults: defaults)

                func makeSentMedia(_ label: String) throws -> (Data, EncryptedRemoteMediaDescriptor) {
                    let plaintext = Data("outgoing-\(label)-\(UUID().uuidString)".utf8)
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
                    return (plaintext, descriptor)
                }

                // 1. RAM-only: the clear that runs when the app goes to the
                // background drops the claim, so the late write stores nothing.
                PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults)
                let (ramPlaintext, ramDescriptor) = try makeSentMedia("ram")
                let ramClaim = service.claimCacheForOutgoingMedia()
                BlossomMediaService.clearEncryptedRemoteMediaCache()
                #expect(service.precacheDecryptedFile(
                    plaintext: ramPlaintext,
                    descriptor: ramDescriptor,
                    claim: ramClaim
                ) == nil)
                #expect(BlossomMediaService.cachedEphemeralPlaintext(for: ramDescriptor) == nil)
                service.releaseCacheClaim(ramClaim)

                // 2. Disk cache: a wipe during the upload also stops the disk write.
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                let (diskPlaintext, diskDescriptor) = try makeSentMedia("disk")
                let diskClaim = service.claimCacheForOutgoingMedia()
                BlossomMediaService.clearEncryptedRemoteMediaCache()
                #expect(service.precacheDecryptedFile(
                    plaintext: diskPlaintext,
                    descriptor: diskDescriptor,
                    claim: diskClaim
                ) == nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: diskDescriptor) == nil)
                service.releaseCacheClaim(diskClaim)

                // 3. A prune that runs during the upload keeps the claim: the
                // sent media is not in history yet, but it is about to be.
                let (keptPlaintext, keptDescriptor) = try makeSentMedia("kept")
                let keptClaim = service.claimCacheForOutgoingMedia()
                BlossomMediaService.pruneEncryptedRemoteMediaCache(retaining: [])
                BlossomMediaService.pruneDecryptedCache(retaining: [])
                let keptURL = try #require(service.precacheDecryptedFile(
                    plaintext: keptPlaintext,
                    descriptor: keptDescriptor,
                    claim: keptClaim
                ))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: keptDescriptor) == keptURL)
                service.releaseCacheClaim(keptClaim)
            }
        }
    }

    @Test("removeCachedDecryptedFile deletes both v2-prefixed and legacy <p>.<ext> cache files")
    func removeCachedDecryptedFileDeletesBothV2AndLegacyFiles() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-remove-legacy-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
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

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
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

    @Test("BlossomMediaService assigns distinct TorURLSession isolation contexts across public and encrypted DM uploads and downloads")
    func blossomTrafficRoutesThroughDistinctIsolationContexts() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-isolation-contexts-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let (defaults, suiteName) = try makeIsolatedDefaults()
                defer {
                    defaults.removePersistentDomain(forName: suiteName)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)

                let sender = try NostrIdentity.generate()
                let pngData = makeMinimalValidPNG()
                let dmPlaintext = try TestAudioFixtures.makeM4A()
                let recordedContexts = Box<[TorURLSession.IsolationContext]>([])
                let uploadedPublicBlob = Box<Data?>(nil)
                let uploadedEncryptedBlob = Box<Data?>(nil)

                let deps = BlossomMediaDependencies(
                    awaitTorReady: { true },
                    isNetworkActivationAllowed: { true },
                    performRequest: { _, _ in
                        Issue.record("Legacy 2-arg performRequest should not run when performIsolatedRequest is set")
                        return (Data(), 500)
                    },
                    performIsolatedRequest: { request, _, context in
                        recordedContexts.withLock { $0.append(context) }
                        switch context {
                        case .blossomPublicUpload:
                            let body = try #require(request.httpBody)
                            uploadedPublicBlob.withLock { $0 = body }
                            let hash = body.sha256Fingerprint()
                            let json = #"{"url":"https://nostr.download/\#(hash).jpg","sha256":"\#(hash)"}"#
                            return (Data(json.utf8), 200)
                        case .blossomPublicDownload:
                            let blob = try #require(uploadedPublicBlob.withLock { $0 })
                            return (blob, 200)
                        case .blossomDMUpload:
                            let body = try #require(request.httpBody)
                            uploadedEncryptedBlob.withLock { $0 = body }
                            let hash = body.sha256Fingerprint()
                            let json = #"{"url":"https://nostr.download/\#(hash).bin","sha256":"\#(hash)"}"#
                            return (Data(json.utf8), 201)
                        case .blossomDMDownload:
                            let blob = try #require(uploadedEncryptedBlob.withLock { $0 })
                            return (blob, 200)
                        default:
                            Issue.record("Unexpected Blossom isolation context: \(context.rawValue)")
                            return (Data(), 500)
                        }
                    },
                    now: { Date() }
                )

                let service = BlossomMediaService(defaults: defaults, dependencies: deps)

                let attachment = try await service.uploadImage(rawData: pngData, senderIdentity: sender)
                _ = try await service.fetchVerifiedImage(for: attachment)
                let descriptor = try await service.uploadEncryptedBlob(
                    plaintext: dmPlaintext,
                    mimeType: "audio/mp4",
                    fileName: "dm-voice.m4a",
                    senderIdentity: sender
                )
                defer { BlossomMediaService.removeCachedDecryptedFile(for: descriptor) }
                let (downloadedDM, _) = try await service.downloadAndDecryptData(descriptor, allowDiskCache: false)
                #expect(downloadedDM == dmPlaintext)

                BlossomMediaService.clearEncryptedRemoteMediaCache()
                let blobURL = try await service.downloadAndDecryptBlob(descriptor)
                #if os(macOS)
                #expect(BlossomMediaService.readCachedDecryptedData(at: blobURL) == dmPlaintext)
                #else
                #expect(try Data(contentsOf: blobURL) == dmPlaintext)
                #endif

                let expectedContexts: [TorURLSession.IsolationContext] = [
                    .blossomPublicUpload,
                    .blossomPublicDownload,
                    .blossomDMUpload,
                    .blossomDMDownload,
                    .blossomDMDownload
                ]
                #expect(recordedContexts.withLock { $0 } == expectedContexts)

                // Overriding `performRequest` clears `performIsolatedRequest` so legacy
                // test doubles continue intercepting requests cleanly.
                let legacyOverrideUsed = Box<Bool>(false)
                var overriddenDeps = deps
                overriddenDeps.performRequest = { _, _ in
                    legacyOverrideUsed.withLock { $0 = true }
                    return (Data(), 204)
                }
                #expect(overriddenDeps.performIsolatedRequest == nil)
                let req = URLRequest(url: try #require(URL(string: "https://nostr.download/test")))
                let (_, status) = try await overriddenDeps.executeRequest(
                    req,
                    maxBytes: 1024,
                    isolationContext: .blossomDMUpload
                )
                #expect(legacyOverrideUsed.withLock { $0 })
                #expect(status == 204)
            }
        }
    }

    @Test("BlossomMediaDependencies.makeLive transmits distinct RFC 1929 SOCKS5 usernames across public and DM Blossom traffic")
    func liveBlossomDependenciesSendDistinctSocks5IsolationCredentials() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-live-socks5-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            let socksServer = try LoopbackSOCKS5AuthServer()
            defer { socksServer.cancel() }

            let portReady = await TestHelpers.waitUntil(
                { socksServer.boundPort.withLock { $0 != nil } },
                timeout: TestConstants.settleTimeout
            )
            try #require(portReady)
            let port = try #require(socksServer.boundPort.withLock { $0 })
            let captured = socksServer.captured

            let torURLSession = TorURLSession(socksHost: "127.0.0.1", socksPort: Int(port))
            defer { torURLSession.rebuild() }
            torURLSession.setProxyMode(useTor: true)
            let epoch = torURLSession.currentEpochNonce

            let sessions: [URLSession] = [
                torURLSession.session(for: .blossomPublicUpload),
                torURLSession.session(for: .blossomPublicDownload),
                torURLSession.session(for: .blossomDMUpload),
                torURLSession.session(for: .blossomDMDownload)
            ]
            #expect(Set(sessions.map { ObjectIdentifier($0) }).count == 4)

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let overlappingServer = "https://nostr.download"
                let (defaults, suiteName) = try makeIsolatedDefaults(serverURL: overlappingServer)
                defer {
                    defaults.removePersistentDomain(forName: suiteName)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                var liveDeps = BlossomMediaDependencies.makeLive(torURLSession: torURLSession)
                liveDeps.awaitTorReady = { true }
                liveDeps.isNetworkActivationAllowed = { true }

                let service = BlossomMediaService(defaults: defaults, dependencies: liveDeps)
                let sender = try NostrIdentity.generate()
                let pngData = makeMinimalValidPNG()

                // 1. Public image upload -> .blossomPublicUpload
                let publicUploadStart = captured.withLock { $0.count }
                do {
                    _ = try await service.uploadImage(rawData: pngData, senderIdentity: sender)
                    Issue.record("Expected loopback SOCKS5 refusal to fail uploadImage")
                } catch {}
                let publicUploadAuths = captured.withLock { Array($0.dropFirst(publicUploadStart)) }
                #expect(!publicUploadAuths.isEmpty)
                #expect(publicUploadAuths.allSatisfy { $0.username == "blossom-public-upload" && $0.password == epoch })

                // 2. Public image download -> .blossomPublicDownload
                let publicAttachment = NostrProtocol.MediaAttachment(
                    url: try #require(URL(string: "\(overlappingServer)/\(String(repeating: "a", count: 64)).jpg")),
                    mimeType: "image/jpeg",
                    sha256Hex: String(repeating: "a", count: 64),
                    sizeBytes: 128,
                    dimensions: "1x1"
                )
                let publicDownloadStart = captured.withLock { $0.count }
                do {
                    _ = try await service.fetchVerifiedImage(for: publicAttachment)
                    Issue.record("Expected loopback SOCKS5 refusal to fail fetchVerifiedImage")
                } catch {}
                let publicDownloadAuths = captured.withLock { Array($0.dropFirst(publicDownloadStart)) }
                #expect(!publicDownloadAuths.isEmpty)
                #expect(publicDownloadAuths.allSatisfy { $0.username == "blossom-public-download" && $0.password == epoch })

                // 3. Private DM/group encrypted upload -> .blossomDMUpload
                let dmPlaintext = Data("wire-dm-payload-\(UUID().uuidString)".utf8)
                let dmUploadStart = captured.withLock { $0.count }
                do {
                    _ = try await service.uploadEncryptedBlob(
                        plaintext: dmPlaintext,
                        mimeType: "audio/mp4",
                        fileName: "voice.m4a",
                        senderIdentity: sender
                    )
                    Issue.record("Expected loopback SOCKS5 refusal to fail uploadEncryptedBlob")
                } catch {}
                let dmUploadAuths = captured.withLock { Array($0.dropFirst(dmUploadStart)) }
                #expect(!dmUploadAuths.isEmpty)
                #expect(dmUploadAuths.allSatisfy { $0.username == "blossom-dm-upload" && $0.password == epoch })

                // 4. Private DM/group encrypted download -> .blossomDMDownload
                let sealed = try EncryptedRemoteMedia.seal(plaintext: dmPlaintext)
                let dmDescriptor = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "\(overlappingServer)/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice.m4a",
                    s: dmPlaintext.count
                )
                let dmDownloadStart = captured.withLock { $0.count }
                do {
                    _ = try await service.downloadAndDecryptData(dmDescriptor, allowDiskCache: false)
                    Issue.record("Expected loopback SOCKS5 refusal to fail downloadAndDecryptData")
                } catch {}
                let dmDownloadAuths = captured.withLock { Array($0.dropFirst(dmDownloadStart)) }
                #expect(!dmDownloadAuths.isEmpty)
                #expect(dmDownloadAuths.allSatisfy { $0.username == "blossom-dm-download" && $0.password == epoch })
            }
        }
    }

    @Test("downloadAndDecryptData enforces strict image UTI matching and audio container validation")
    func downloadAndDecryptDataEnforcesStrictImageAndAudioContainerValidation() async throws {
        let isolatedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("blossom-strict-containers-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: isolatedCache) }

        try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
            let (defaults, suiteName) = try makeIsolatedDefaults()
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                BlossomMediaService.clearEncryptedRemoteMediaCache()
            }

            @MainActor
            func makeDownloadService(ciphertext: Data) -> BlossomMediaService {
                BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in (ciphertext, 200) },
                        now: { Date() }
                    )
                )
            }

            // 1. Valid JPEG disguised as `image/png` (UTI mismatch) -> rejected with `.invalidImage`.
            let jpegBytes = TestImageFixtures.makeJPEG(width: 4, height: 4)
            let sealedSpoofedPNG = try EncryptedRemoteMedia.seal(plaintext: jpegBytes)
            let spoofedPNGDesc = EncryptedRemoteMediaDescriptor(
                v: 1,
                u: "https://cdn.example.com/\(sealedSpoofedPNG.cipherSha256Hex).bin",
                k: Base64URLCoding.encode(sealedSpoofedPNG.keyData),
                h: sealedSpoofedPNG.cipherSha256Hex,
                p: sealedSpoofedPNG.plainSha256Hex,
                m: "image/png",
                n: "spoofed.png",
                s: jpegBytes.count
            )
            await #expect(throws: BlossomMediaError.invalidImage) {
                _ = try await makeDownloadService(ciphertext: sealedSpoofedPNG.ciphertext)
                    .downloadAndDecryptData(spoofedPNGDesc, allowDiskCache: false)
            }

            // 2. Unsupported image MIME (`image/tiff`) -> rejected with `.invalidImage`.
            let tiffHeader = Data([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])
            let sealedTIFF = try EncryptedRemoteMedia.seal(plaintext: tiffHeader)
            let tiffDesc = EncryptedRemoteMediaDescriptor(
                v: 1,
                u: "https://cdn.example.com/\(sealedTIFF.cipherSha256Hex).bin",
                k: Base64URLCoding.encode(sealedTIFF.keyData),
                h: sealedTIFF.cipherSha256Hex,
                p: sealedTIFF.plainSha256Hex,
                m: "image/tiff",
                n: "bad.tiff",
                s: tiffHeader.count
            )
            await #expect(throws: BlossomMediaError.invalidImage) {
                _ = try await makeDownloadService(ciphertext: sealedTIFF.ciphertext)
                    .downloadAndDecryptData(tiffDesc, allowDiskCache: false)
            }

            // 3. Plain text / non-audio bytes disguised as `audio/mp4` -> rejected with `.invalidAudio`.
            let bogusAudio = Data("not-an-m4a-voice-note-\(UUID().uuidString)".utf8)
            let sealedBogusAudio = try EncryptedRemoteMedia.seal(plaintext: bogusAudio)
            let bogusAudioDesc = EncryptedRemoteMediaDescriptor(
                v: 1,
                u: "https://cdn.example.com/\(sealedBogusAudio.cipherSha256Hex).bin",
                k: Base64URLCoding.encode(sealedBogusAudio.keyData),
                h: sealedBogusAudio.cipherSha256Hex,
                p: sealedBogusAudio.plainSha256Hex,
                m: "audio/mp4",
                n: "fake.m4a",
                s: bogusAudio.count
            )
            await #expect(throws: BlossomMediaError.invalidAudio) {
                _ = try await makeDownloadService(ciphertext: sealedBogusAudio.ciphertext)
                    .downloadAndDecryptData(bogusAudioDesc, allowDiskCache: false)
            }

            // 4. Oversized-duration WAV (> 600s cap) -> rejected with `.invalidAudio`.
            let oversizedWAV = TestAudioFixtures.makeWAV(sampleRate: 10, sampleCount: 7_000)
            let sealedOversizedWAV = try EncryptedRemoteMedia.seal(plaintext: oversizedWAV)
            let oversizedWAVDesc = EncryptedRemoteMediaDescriptor(
                v: 1,
                u: "https://cdn.example.com/\(sealedOversizedWAV.cipherSha256Hex).bin",
                k: Base64URLCoding.encode(sealedOversizedWAV.keyData),
                h: sealedOversizedWAV.cipherSha256Hex,
                p: sealedOversizedWAV.plainSha256Hex,
                m: "audio/wav",
                n: "giant.wav",
                s: oversizedWAV.count
            )
            await #expect(throws: BlossomMediaError.invalidAudio) {
                _ = try await makeDownloadService(ciphertext: sealedOversizedWAV.ciphertext)
                    .downloadAndDecryptData(oversizedWAVDesc, allowDiskCache: false)
            }

            // 5. Valid WAV container with matching `audio/wav` MIME succeeds.
            let validWAV = TestAudioFixtures.makeWAV()
            let sealedValidWAV = try EncryptedRemoteMedia.seal(plaintext: validWAV)
            let validWAVDesc = EncryptedRemoteMediaDescriptor(
                v: 1,
                u: "https://cdn.example.com/\(sealedValidWAV.cipherSha256Hex).bin",
                k: Base64URLCoding.encode(sealedValidWAV.keyData),
                h: sealedValidWAV.cipherSha256Hex,
                p: sealedValidWAV.plainSha256Hex,
                m: "audio/wav",
                n: "ok.wav",
                s: validWAV.count
            )
            let (downloadedWAV, _) = try await makeDownloadService(ciphertext: sealedValidWAV.ciphertext)
                .downloadAndDecryptData(validWAVDesc, allowDiskCache: false)
            #expect(downloadedWAV == validWAV)
        }
    }

    #if os(macOS)
    @Test("macOS private Blossom cache encrypts files at rest with ChaChaPoly, decrypts for downsampling, and crypto-shreds on panic wipe")
    func macOSEncryptedPrivateCacheRoundTripAndPanicWipe() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-macos-enc-cache-\(UUID().uuidString)", isDirectory: true)
            let backupDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("blossom-macos-enc-backup-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: isolatedCache)
                try? FileManager.default.removeItem(at: backupDir)
            }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let (defaults, suiteName) = try makeIsolatedDefaults()
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suiteName)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                let markerSecret = Data("TOP-SECRET-JPEG-COMMENT-PAYLOAD".utf8)
                let jpegBytes = TestImageFixtures.makeJPEG(width: 8, height: 8, comment: markerSecret)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: jpegBytes)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://cdn.example.com/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "secret.jpg",
                    s: jpegBytes.count
                )

                let networkHits = Box<Int>(0)
                let service = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            networkHits.withLock { $0 += 1 }
                            return (sealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )

                let (firstPlaintext, cachedURLOpt) = try await service.downloadAndDecryptData(descriptor, allowDiskCache: true)
                let cachedURL = try #require(cachedURLOpt)
                #expect(firstPlaintext == jpegBytes)
                #expect(networkHits.withLock { $0 } == 1)

                // On-disk bytes must be ChaChaPoly-sealed with magic header, 0o600 permissions, and zero plaintext leakage.
                let rawOnDisk = try Data(contentsOf: cachedURL)
                #expect(rawOnDisk.starts(with: BlossomMediaService.macOSCacheMagic))
                #expect(rawOnDisk != jpegBytes)
                #expect(rawOnDisk.range(of: markerSecret) == nil)
                let attrs = try FileManager.default.attributesOfItem(atPath: cachedURL.path)
                #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

                // Disk cache hit decrypts transparently without network I/O.
                let (cachedPlaintext, secondURL) = try await service.downloadAndDecryptData(descriptor, allowDiskCache: true)
                #expect(cachedPlaintext == jpegBytes)
                #expect(secondURL == cachedURL)
                #expect(networkHits.withLock { $0 } == 1)

                // ImageDownsampler transparently decrypts the sealed cache file in memory.
                let downsampled = ImageDownsampler.loadDownsampledImage(from: cachedURL, maxPixelSize: 64)
                #expect(downsampled != nil)

                // Moving/renaming the sealed file breaks its filename-bound AAD and fails closed.
                try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
                let renamedCopy = backupDir.appendingPathComponent("renamed-other.jpg")
                try rawOnDisk.write(to: renamedCopy, options: .atomic)
                #expect(BlossomMediaService.readCachedDecryptedData(at: renamedCopy) == nil)
                #expect(ImageDownsampler.loadDownsampledImage(from: renamedCopy, maxPixelSize: 64) == nil)

                // Keep a same-named backup copy prior to panic wipe.
                let sameNameCopy = backupDir.appendingPathComponent(cachedURL.lastPathComponent)
                try rawOnDisk.write(to: sameNameCopy, options: .atomic)
                #expect(BlossomMediaService.readCachedDecryptedData(at: sameNameCopy) == jpegBytes)

                // Panic wipe deletes cache directory AND crypto-shreds the macOS cache Keychain key.
                service.resetForPanic()
                #expect(!FileManager.default.fileExists(atPath: cachedURL.path))
                #expect(BlossomMediaService.readCachedDecryptedData(at: sameNameCopy) == nil)
                #expect(ImageDownsampler.loadDownsampledImage(from: sameNameCopy, maxPixelSize: 64) == nil)
            }
        }
    }
    #endif
}

private struct CapturedSocksAuth: Equatable, Sendable {
    let username: String
    let password: String
}

private final class LoopbackSOCKS5AuthServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "blossom.tor.socks5.test.server")
    let boundPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
    let captured = OSAllocatedUnfairLock(initialState: [CapturedSocksAuth]())

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let boundPort = self.boundPort
        let captured = self.captured
        let queue = self.queue

        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state, let port = listener?.port?.rawValue {
                boundPort.withLock { $0 = port }
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 2, maximumLength: 260) { greeting, _, _, err in
                guard err == nil, let greeting, greeting.count >= 2, greeting[0] == 0x05 else {
                    conn.cancel()
                    return
                }
                let nmethods = Int(greeting[1])
                let finishGreeting: @Sendable (Data) -> Void = { fullGreeting in
                    guard fullGreeting.count >= 2 + nmethods else {
                        conn.cancel()
                        return
                    }
                    conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { sendErr in
                        guard sendErr == nil else {
                            conn.cancel()
                            return
                        }
                        conn.receive(minimumIncompleteLength: 3, maximumLength: 520) { authData, _, _, authErr in
                            guard authErr == nil, let authData, authData.count >= 3, authData[0] == 0x01 else {
                                conn.cancel()
                                return
                            }
                            let ulen = Int(authData[1])
                            guard authData.count >= 2 + ulen + 1 else {
                                conn.cancel()
                                return
                            }
                            let uBytes = authData.subdata(in: 2..<(2 + ulen))
                            let plen = Int(authData[2 + ulen])
                            guard authData.count >= 3 + ulen + plen else {
                                conn.cancel()
                                return
                            }
                            let pBytes = authData.subdata(in: (3 + ulen)..<(3 + ulen + plen))
                            let user = String(data: uBytes, encoding: .utf8) ?? ""
                            let pass = String(data: pBytes, encoding: .utf8) ?? ""
                            captured.withLock { $0.append(CapturedSocksAuth(username: user, password: pass)) }
                            conn.send(content: Data([0x01, 0x00]), completion: .contentProcessed { _ in
                                conn.receive(minimumIncompleteLength: 4, maximumLength: 520) { _, _, _, _ in
                                    conn.send(
                                        content: Data([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0]),
                                        completion: .contentProcessed { _ in conn.cancel() }
                                    )
                                }
                            })
                        }
                    })
                }
                if greeting.count >= 2 + nmethods {
                    finishGreeting(greeting)
                } else {
                    let missing = (2 + nmethods) - greeting.count
                    conn.receive(minimumIncompleteLength: missing, maximumLength: missing) { rest, _, _, _ in
                        finishGreeting(greeting + (rest ?? Data()))
                    }
                }
            }
        }
        listener.start(queue: queue)
    }

    func cancel() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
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
