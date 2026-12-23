//
// BlossomMediaService+EncryptedMedia.swift
// bitchat
//
// End-to-end encrypted remote media upload and verified AES-GCM download/decryption
// routed over Blossom servers for 1:1 DMs and private groups.
//
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import Foundation

extension BlossomMediaService {
    private func isDownloadValid(
        panicGen: UInt64,
        token: UInt64
    ) -> Bool {
        !Task.isCancelled
            && panicGeneration == panicGen
            && Self.cacheState.isCurrent(token: token)
    }

    /// Removes the decrypted local cache file (both current `v2-` and legacy
    /// `<p>.<ext>` layouts) and ephemeral RAM buffer for a single encrypted
    /// remote media attachment and purges decoded image/waveform caches.

    /// Encrypts `plaintext` locally with AES-256-GCM and uploads ONLY the opaque
    /// ciphertext blob to Blossom. Default public BUD-02 servers receive a
    /// per-attempt throwaway Nostr auth key so encrypted DM/group uploads never
    /// expose the sender's persistent primary Nostr identity; explicit custom
    /// `serverURLKey` overrides retain `senderIdentity`.
    func uploadEncryptedBlob(
        plaintext: Data,
        mimeType: String,
        fileName: String,
        senderIdentity: NostrIdentity
    ) async throws -> EncryptedRemoteMediaDescriptor {
        let generation = panicGeneration
        guard !plaintext.isEmpty, plaintext.count <= Self.maxEncryptedMediaBytes else {
            throw BlossomMediaError.payloadTooLarge
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard await dependencies.awaitTorReady() else {
            throw BlossomMediaError.torNotReady
        }
        guard panicGeneration == generation else {
            throw CancellationError()
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        _ = try resolveUploadTarget(
            defaultServerURLStrings: Self.defaultEncryptedBlobServerURLStrings
        )

        let sealed = try await Task.detached(priority: .userInitiated) {
            try EncryptedRemoteMedia.seal(plaintext: plaintext)
        }.value
        guard panicGeneration == generation else {
            throw CancellationError()
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        let target = try resolveUploadTarget(
            defaultServerURLStrings: Self.defaultEncryptedBlobServerURLStrings
        )

        let returnedURL = try await performBlossomUpload(
            body: sealed.ciphertext,
            sha256Hex: sealed.cipherSha256Hex,
            contentType: "application/octet-stream",
            timeoutInterval: 45,
            isolationContext: .blossomDMUpload,
            makeSenderIdentity: {
                target.isCustomServer ? senderIdentity : try NostrIdentity.generate()
            },
            candidateBaseURLs: target.urls,
            isCustomServer: target.isCustomServer,
            expectedPanicGeneration: generation
        )

        let trimmedName = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateName = trimmedName.isEmpty ? "" : URL(fileURLWithPath: trimmedName).lastPathComponent
        let cleanName = (candidateName.isEmpty || candidateName == "/" || candidateName == "." || candidateName == "..")
            ? "media.\(mimeType.lowercased().hasPrefix("audio/") ? "m4a" : "jpg")"
            : candidateName
        return EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: returnedURL.absoluteString,
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: mimeType,
            n: cleanName,
            s: plaintext.count
        )
    }

    /// Downloads an encrypted Blossom blob, verifies its ciphertext SHA-256,
    /// decrypts locally with AES-256-GCM, and verifies its plaintext SHA-256.
    /// When `allowDiskCache` is false OR Stealth/RAM-only history mode is active
    /// (`!PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)`), keeps
    /// the decrypted bytes strictly in memory (`cachedFileURL == nil`).
    /// `mayWriteDisk` is the caller's own rule. It is asked right before a
    /// write, because the rule can change while the download waits.
    func downloadAndDecryptData(
        _ descriptor: EncryptedRemoteMediaDescriptor,
        allowDiskCache: Bool = true,
        mayWriteDisk: (@MainActor () -> Bool)? = nil
    ) async throws -> (plaintext: Data, cachedFileURL: URL?) {
        let generation = panicGeneration
        let scope = Self.cacheScopeKey()
        guard let hashKey = Self.decryptedCacheKey(for: descriptor) else {
            throw EncryptedRemoteMediaError.invalidKey
        }
        let fileKey = Self.decryptedCacheFileName(for: descriptor)
        let downloadToken = Self.cacheState.beginDownload(scope: scope, hashKey: hashKey, fileKey: fileKey)
        defer { Self.cacheState.endDownload(token: downloadToken) }
        let effectiveAllowDiskCache = allowDiskCache && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)

        if effectiveAllowDiskCache,
           let cached = Self.cachedDecryptedFileURL(for: descriptor) {
            let cachedData = await Task.detached(priority: .userInitiated) {
                BlossomMediaService.readCachedDecryptedData(at: cached)
            }.value
            guard isDownloadValid(panicGen: generation, token: downloadToken) else {
                throw CancellationError()
            }
            if let data = cachedData {
                return (data, cached)
            }
        }
        if let ramCached = Self.cachedEphemeralPlaintext(for: descriptor) {
            if effectiveAllowDiskCache, mayWriteDisk?() ?? true {
                guard let localURL = Self.cacheState.performStoreIfCurrent(token: downloadToken, operation: {
                    Self.precacheDecryptedFile(
                        plaintext: ramCached,
                        descriptor: descriptor,
                        defaults: defaults,
                        allowDiskCache: true
                    )
                }) else {
                    throw CancellationError()
                }
                return (ramCached, localURL)
            }
            return (ramCached, nil)
        }

        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard await dependencies.awaitTorReady() else {
            throw BlossomMediaError.torNotReady
        }
        guard isDownloadValid(panicGen: generation, token: downloadToken) else {
            throw CancellationError()
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard let url = NostrProtocol.validatedRemoteHTTPSURL(descriptor.u) else {
            throw BlossomMediaError.invalidServerURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 45

        let (ciphertext, statusCode) = try await dependencies.executeRequest(
            request,
            maxBytes: Self.maxDownloadBytes,
            isolationContext: .blossomDMDownload
        )
        guard isDownloadValid(panicGen: generation, token: downloadToken) else {
            throw CancellationError()
        }
        guard (200...299).contains(statusCode) else {
            throw BlossomMediaError.downloadFailed(statusCode)
        }

        let plaintext = try await Task.detached(priority: .userInitiated) {
            try EncryptedRemoteMedia.open(ciphertext: ciphertext, descriptor: descriptor)
        }.value
        guard isDownloadValid(panicGen: generation, token: downloadToken) else {
            throw CancellationError()
        }

        if descriptor.isImage {
            let mimeType = descriptor.m
            let validImage = await Task.detached(priority: .userInitiated) {
                guard let mime = MimeType(mimeType),
                      mime.category == .image,
                      mime.isAllowed,
                      mime.matches(data: plaintext) else {
                    return false
                }
                return ImageContainerValidator.validate(data: plaintext, mime: mime) == nil
            }.value
            guard isDownloadValid(panicGen: generation, token: downloadToken) else {
                throw CancellationError()
            }
            guard validImage else {
                throw BlossomMediaError.invalidImage
            }
        } else if descriptor.isAudio {
            let mimeType = descriptor.m
            let validAudio = await Task.detached(priority: .userInitiated) {
                guard let mime = MimeType(mimeType),
                      mime.category == .audio,
                      mime.isAllowed,
                      mime.matches(data: plaintext) else {
                    return false
                }
                return AudioContainerValidator.validate(data: plaintext, mime: mime) == nil
            }.value
            guard isDownloadValid(panicGen: generation, token: downloadToken) else {
                throw CancellationError()
            }
            guard validAudio else {
                throw BlossomMediaError.invalidAudio
            }
        }

        guard panicGeneration == generation, !Task.isCancelled else {
            throw CancellationError()
        }
        // Re-evaluate persistence policy after async work so switching into Stealth
        // Mode mid-download never writes decrypted plaintext to disk.
        let canWriteDiskNow = allowDiskCache
            && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
            && (mayWriteDisk?() ?? true)
        let testOverrideDir = BlossomMediaCacheTestScope.directoryOverride
        let defaultsBox = SendableDefaultsRef(defaults)
        let stored: (wroteDisk: Bool, localURL: URL?)? = await Task.detached(priority: .userInitiated) {
            let runStore: () -> (wroteDisk: Bool, localURL: URL?)? = {
                BlossomMediaService.cacheState.performStoreIfCurrent(token: downloadToken) {
                    if canWriteDiskNow {
                        let localURL = BlossomMediaService.precacheDecryptedFile(
                            plaintext: plaintext,
                            descriptor: descriptor,
                            defaults: defaultsBox.defaults,
                            allowDiskCache: true
                        )
                        return (true, localURL)
                    } else {
                        _ = BlossomMediaService.precacheDecryptedFile(
                            plaintext: plaintext,
                            descriptor: descriptor,
                            defaults: defaultsBox.defaults,
                            allowDiskCache: false
                        )
                        return (false, nil)
                    }
                }
            }
            if let testOverrideDir {
                return BlossomMediaCacheTestScope.$directoryOverride.withValue(testOverrideDir) {
                    runStore()
                }
            }
            return runStore()
        }.value
        guard panicGeneration == generation, !Task.isCancelled else {
            throw CancellationError()
        }
        guard let stored else {
            throw CancellationError()
        }
        if stored.wroteDisk {
            guard let localURL = stored.localURL else {
                throw BlossomMediaError.invalidResponse
            }
            return (plaintext, localURL)
        }
        return (plaintext, nil)
    }

    /// Downloads an encrypted Blossom blob, verifies its ciphertext SHA-256,
    /// decrypts locally with AES-256-GCM, verifies its plaintext SHA-256, and
    /// caches the decrypted file when disk persistence is permitted.
    /// Throws `BlossomMediaError.diskCacheDisabled` before issuing any network
    /// request when `allowDiskCache` is false or Stealth Mode / RAM-only
    /// history is active.
    func downloadAndDecryptBlob(
        _ descriptor: EncryptedRemoteMediaDescriptor,
        allowDiskCache: Bool = true,
        mayWriteDisk: (@MainActor () -> Bool)? = nil
    ) async throws -> URL {
        guard allowDiskCache,
              PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) else {
            throw BlossomMediaError.diskCacheDisabled
        }
        // Short-circuit disk cache hits without reading multi-MB plaintext into RAM
        // just to discard it and return the URL.
        if (mayWriteDisk?() ?? true),
           let cached = Self.cachedDecryptedFileURL(for: descriptor) {
            return cached
        }
        let (_, localURL) = try await downloadAndDecryptData(
            descriptor,
            allowDiskCache: true,
            mayWriteDisk: mayWriteDisk
        )
        guard let localURL else {
            throw BlossomMediaError.diskCacheDisabled
        }
        return localURL
    }
}
