//
// BlossomMediaService.swift
// bitchat
//
// BUD-01/BUD-02 Blossom media upload and SHA-256-verified image download
// routed fail-closed through TorURLSession when Tor is enabled.
// Strips all EXIF/GPS metadata on upload and validates container dimensions
// + cryptographic SHA-256 digest before rendering any remote image.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation
import ImageIO
import Tor
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum BlossomMediaError: Error, LocalizedError, Equatable {
    case torNotReady
    case networkDisabled
    case invalidServerURL
    case invalidImage
    case payloadTooLarge
    case uploadFailed(Int)
    case invalidResponse
    case hashMismatch

    var errorDescription: String? {
        switch self {
        case .torNotReady:
            return "Tor is still connecting"
        case .networkDisabled:
            return "Network access is currently disabled"
        case .invalidServerURL:
            return "Invalid Blossom server URL"
        case .invalidImage:
            return "Could not process image"
        case .payloadTooLarge:
            return "Media exceeds size limit"
        case .uploadFailed(let status):
            return "Upload failed (HTTP \(status))"
        case .invalidResponse:
            return "Invalid Blossom server response"
        case .hashMismatch:
            return "Downloaded media failed SHA-256 integrity check"
        }
    }
}

struct BlossomMediaDependencies {
    var awaitTorReady: @Sendable () async -> Bool
    var isNetworkActivationAllowed: @MainActor () -> Bool
    var performRequest: @Sendable (URLRequest, Int) async throws -> (Data, Int)
    var now: () -> Date

    static let live = BlossomMediaDependencies(
        awaitTorReady: {
            guard NetworkActivationService.persistedTorPreference() else { return true }
            return await TorManager.shared.awaitReady()
        },
        isNetworkActivationAllowed: {
            NetworkActivationService.shared.activationAllowed
        },
        performRequest: { request, maxBytes in
            let session = await MainActor.run { TorURLSession.shared.session }
            return try await BlossomChunkedHTTPReader.fetch(
                request: request,
                using: session,
                maximumBytes: maxBytes
            )
        },
        now: Date.init
    )
}

@MainActor
final class BlossomMediaService {
    static let shared = BlossomMediaService()

    nonisolated static let defaultServerURLString = "https://blossom.primal.net"
    nonisolated static let serverURLKey = "bitchat.blossom.serverURL"
    nonisolated static let maxUploadDimension: CGFloat = 1_024
    nonisolated static let maxUploadBytes = 512 * 1024
    nonisolated static let maxDownloadBytes = 4 * 1024 * 1024
    private static let authExpirySeconds: TimeInterval = 5 * 60

    private final class VerifiedImageCache: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private let cache: NSCache<NSString, ImageDownsampler.PlatformImage> = {
            let c = NSCache<NSString, ImageDownsampler.PlatformImage>()
            c.countLimit = 32
            c.totalCostLimit = 24 * 1024 * 1024
            return c
        }()

        func lookup(_ key: String) -> (image: ImageDownsampler.PlatformImage?, generation: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            return (cache.object(forKey: key as NSString), generation)
        }

        func store(_ image: ImageDownsampler.PlatformImage, for key: String, cost: Int, expectedGeneration: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            guard generation == expectedGeneration else { return }
            cache.setObject(image, forKey: key as NSString, cost: cost)
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            generation &+= 1
            cache.removeAllObjects()
        }
    }

    private let cache = VerifiedImageCache()
    private var panicGeneration: UInt64 = 0
    private var cacheInvalidationGenerationByHash: [String: UInt64] = [:]
    private let defaults: UserDefaults
    private let dependencies: BlossomMediaDependencies

    init(
        defaults: UserDefaults = .standard,
        dependencies: BlossomMediaDependencies = .live
    ) {
        self.defaults = defaults
        self.dependencies = dependencies
    }

    var serverURLString: String {
        get {
            defaults.string(forKey: Self.serverURLKey)?.trimmedOrNilIfEmpty ?? Self.defaultServerURLString
        }
        set {
            let trimmed = newValue.trimmed
            if trimmed.isEmpty {
                defaults.removeObject(forKey: Self.serverURLKey)
            } else {
                defaults.set(trimmed, forKey: Self.serverURLKey)
            }
        }
    }

    func cachedImage(for sha256Hex: String) -> ImageDownsampler.PlatformImage? {
        cache.lookup(sha256Hex.lowercased()).image
    }

    /// Strips all EXIF/GPS metadata by re-rendering a clean JPEG bitmap capped
    /// to `maxUploadDimension` and `maxUploadBytes`.
    nonisolated static func stripMetadataAndCompressJPEG(
        from imageData: Data,
        maxDimension: CGFloat = maxUploadDimension
    ) -> (jpegData: Data, width: Int, height: Int)? {
        guard !imageData.isEmpty, imageData.count <= 16 * 1024 * 1024 else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(imageData as CFData, options),
              ImageContainerValidator.validateDimensions(
                of: source,
                maxDimensionPixels: ImageUtils.maxSourceDimensionPixels,
                maxTotalPixels: ImageUtils.maxSourceTotalPixels
              ) == nil else {
            return nil
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(ceil(maxDimension)))
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }

        // Fast path: 0.80 quality fits most images in a single encode.
        if let encoded = encodeCleanJPEG(cgImage: cgImage, quality: 0.80),
           encoded.count <= maxUploadBytes {
            return (encoded, cgImage.width, cgImage.height)
        }
        // Binary-search [0.30, 0.80] in <= 3 encodes instead of linear stepping.
        var lo: CGFloat = 0.30
        var hi: CGFloat = 0.80
        var best: Data?
        for _ in 0..<3 {
            let mid = (lo + hi) * 0.5
            if let encoded = encodeCleanJPEG(cgImage: cgImage, quality: mid),
               encoded.count <= maxUploadBytes {
                best = encoded
                lo = mid
            } else {
                hi = mid
            }
        }
        if let best {
            return (best, cgImage.width, cgImage.height)
        }
        if let minEncoded = encodeCleanJPEG(cgImage: cgImage, quality: 0.30),
           minEncoded.count <= maxUploadBytes {
            return (minEncoded, cgImage.width, cgImage.height)
        }
        return nil
    }

    nonisolated private static func encodeCleanJPEG(cgImage: CGImage, quality: CGFloat) -> Data? {
        let mutable = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutable,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        // Only write compression quality — no EXIF, GPS, TIFF, or MakerNote dictionaries.
        let properties = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, cgImage, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutable as Data
    }

    /// Uploads EXIF-stripped JPEG bytes to the configured Blossom server using
    /// a signed BUD-02 kind-24242 auth header over Tor (fail-closed when Tor is on).
    func uploadImage(
        rawData: Data,
        senderIdentity: NostrIdentity
    ) async throws -> NostrProtocol.MediaAttachment {
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard await dependencies.awaitTorReady() else {
            throw BlossomMediaError.torNotReady
        }
        guard let baseURL = NostrProtocol.validatedRemoteHTTPSURL(serverURLString) else {
            throw BlossomMediaError.invalidServerURL
        }
        guard let processed = await Task.detached(priority: .userInitiated, operation: {
            Self.stripMetadataAndCompressJPEG(from: rawData)
        }).value else {
            throw BlossomMediaError.invalidImage
        }

        let sha256Hex = processed.jpegData.sha256Fingerprint()
        let now = dependencies.now()
        let authEvent = try NostrProtocol.createBlossomUploadAuthEvent(
            sha256Hex: sha256Hex,
            expiration: now.addingTimeInterval(Self.authExpirySeconds),
            senderIdentity: senderIdentity,
            createdAt: now
        )
        let authJSON = try authEvent.jsonString()
        let authHeader = "Nostr " + Data(authJSON.utf8).base64EncodedString()

        let uploadURL = baseURL.appendingPathComponent("upload")
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "PUT"
        request.httpBody = processed.jpegData
        request.timeoutInterval = 30
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (responseData, statusCode) = try await dependencies.performRequest(request, 64 * 1024)
        guard (200...299).contains(statusCode) else {
            throw BlossomMediaError.uploadFailed(statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let returnedURLString = json["url"] as? String,
              let returnedURL = NostrProtocol.validatedRemoteHTTPSURL(returnedURLString) else {
            throw BlossomMediaError.invalidResponse
        }
        let returnedHash = (json["sha256"] as? String)?.lowercased() ?? sha256Hex
        guard returnedHash == sha256Hex else {
            throw BlossomMediaError.hashMismatch
        }
        return NostrProtocol.MediaAttachment(
            url: returnedURL,
            mimeType: "image/jpeg",
            sha256Hex: sha256Hex,
            sizeBytes: processed.jpegData.count,
            dimensions: "\(processed.width)x\(processed.height)"
        )
    }

    /// Downloads a remote Blossom image over Tor (when enabled), verifies its
    /// exact SHA-256 digest against `attachment.sha256Hex`, validates image
    /// dimensions, and caches the downsampled result in RAM.
    func fetchVerifiedImage(for attachment: NostrProtocol.MediaAttachment) async throws -> ImageDownsampler.PlatformImage {
        let key = attachment.sha256Hex.lowercased()
        let lookup = cache.lookup(key)
        if let cached = lookup.image {
            return cached
        }
        let generation = lookup.generation

        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard await dependencies.awaitTorReady() else {
            throw BlossomMediaError.torNotReady
        }
        guard NostrProtocol.validatedRemoteHTTPSURL(attachment.url.absoluteString) != nil else {
            throw BlossomMediaError.invalidServerURL
        }

        var request = URLRequest(url: attachment.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30

        let (data, statusCode) = try await dependencies.performRequest(request, Self.maxDownloadBytes)
        guard (200...299).contains(statusCode) else {
            throw BlossomMediaError.uploadFailed(statusCode)
        }
        guard data.sha256Fingerprint() == key else {
            throw BlossomMediaError.hashMismatch
        }

        guard let decoded = await Task.detached(priority: .userInitiated, operation: {
            Self.decodeDownsampledCGImage(from: data, maxPixelSize: ImageDownsampler.inlineMaxPixelSize)
        }).value else {
            throw BlossomMediaError.invalidImage
        }
        let image: ImageDownsampler.PlatformImage
        #if os(iOS)
        image = UIImage(cgImage: decoded.cgImage)
        #else
        image = NSImage(
            cgImage: decoded.cgImage,
            size: NSSize(width: decoded.cgImage.width, height: decoded.cgImage.height)
        )
        #endif
        cache.store(image, for: key, cost: decoded.cost, expectedGeneration: generation)
        return image
    }

    nonisolated private static func decodeDownsampledCGImage(
        from data: Data,
        maxPixelSize: Int
    ) -> (cgImage: CGImage, cost: Int)? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              ImageContainerValidator.validateDimensions(of: source) == nil else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let cost = max(1, cgImage.width * cgImage.height * 4)
        return (cgImage, cost)
    }

    /// Panic-wipe hook: clears cached decrypted/verified remote images,
    /// invalidates in-flight remote-media cache writes, and resets any custom
    /// Blossom server preference.
    func resetForPanic() {
        panicGeneration &+= 1
        cacheInvalidationGenerationByHash.removeAll()
        cache.reset()
        defaults.removeObject(forKey: Self.serverURLKey)
        Self.clearEncryptedRemoteMediaCache()
    }

    // MARK: - End-to-End Encrypted Remote Media (1:1 DMs & Groups)

    nonisolated static let maxEncryptedMediaBytes = 2 * 1024 * 1024

    nonisolated static func encryptedMediaCacheDirectory(create: Bool = false) throws -> URL {
        let base = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: create
        )
        let dir = base.appendingPathComponent("bitchat-encrypted-media", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    nonisolated static func cachedDecryptedFileURL(for descriptor: EncryptedRemoteMediaDescriptor) -> URL? {
        guard let dir = try? encryptedMediaCacheDirectory(create: false) else { return nil }
        let safeHash = descriptor.p.lowercased().filter { $0.isHexDigit }
        guard safeHash.count == 64 else { return nil }
        let url = dir.appendingPathComponent("\(safeHash).\(descriptor.safeFileExtension)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    nonisolated static func precacheDecryptedFile(
        plaintext: Data,
        descriptor: EncryptedRemoteMediaDescriptor
    ) -> URL? {
        guard let dir = try? encryptedMediaCacheDirectory(create: true) else { return nil }
        let safeHash = descriptor.p.lowercased().filter { $0.isHexDigit }
        guard safeHash.count == 64 else { return nil }
        let target = dir.appendingPathComponent("\(safeHash).\(descriptor.safeFileExtension)")
        do {
            #if os(iOS)
            try plaintext.write(to: target, options: [.atomic, .completeFileProtection])
            #else
            try plaintext.write(to: target, options: [.atomic])
            #endif
            return target
        } catch {
            return nil
        }
    }

    nonisolated static func clearEncryptedRemoteMediaCache() {
        guard let dir = try? encryptedMediaCacheDirectory(create: false) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Invalidates any in-flight download for `descriptor`'s plaintext hash
    /// (so a pending `/clear` or message deletion cannot write stale plaintext
    /// after removal) and deletes any file already cached on disk.
    func invalidateEncryptedMediaCache(for descriptor: EncryptedRemoteMediaDescriptor) {
        let hashKey = descriptor.p.lowercased()
        cacheInvalidationGenerationByHash[hashKey, default: 0] &+= 1
        Self.removeCachedDecryptedFile(for: descriptor)
    }

    private func isDownloadValid(panicGen: UInt64, hashKey: String, hashGen: UInt64) -> Bool {
        !Task.isCancelled
            && panicGeneration == panicGen
            && (cacheInvalidationGenerationByHash[hashKey] ?? 0) == hashGen
    }

    /// Removes the decrypted local cache file for a single encrypted remote
    /// media attachment and purges decoded image/waveform caches.
    static func removeCachedDecryptedFile(for descriptor: EncryptedRemoteMediaDescriptor) {
        guard let url = cachedDecryptedFileURL(for: descriptor) else { return }
        ImageDownsampler.purge(url: url)
        WaveformCache.shared.purge(url: url)
        try? FileManager.default.removeItem(at: url)
    }

    /// Encrypts `plaintext` locally with AES-256-GCM and uploads ONLY the opaque
    /// ciphertext blob to the configured Blossom server.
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
        guard let baseURL = NostrProtocol.validatedRemoteHTTPSURL(serverURLString) else {
            throw BlossomMediaError.invalidServerURL
        }

        let sealed = try await Task.detached(priority: .userInitiated) {
            try EncryptedRemoteMedia.seal(plaintext: plaintext)
        }.value
        guard panicGeneration == generation else {
            throw CancellationError()
        }

        let now = dependencies.now()
        let authEvent = try NostrProtocol.createBlossomUploadAuthEvent(
            sha256Hex: sealed.cipherSha256Hex,
            expiration: now.addingTimeInterval(Self.authExpirySeconds),
            senderIdentity: senderIdentity,
            createdAt: now
        )
        let authJSON = try authEvent.jsonString()
        let authHeader = "Nostr " + Data(authJSON.utf8).base64EncodedString()

        let uploadURL = baseURL.appendingPathComponent("upload")
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "PUT"
        request.httpBody = sealed.ciphertext
        request.timeoutInterval = 45
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (responseData, statusCode) = try await dependencies.performRequest(request, 64 * 1024)
        guard panicGeneration == generation else {
            throw CancellationError()
        }
        guard (200...299).contains(statusCode) else {
            throw BlossomMediaError.uploadFailed(statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let returnedURLString = json["url"] as? String,
              let returnedURL = NostrProtocol.validatedRemoteHTTPSURL(returnedURLString) else {
            throw BlossomMediaError.invalidResponse
        }
        let returnedHash = (json["sha256"] as? String)?.lowercased() ?? sealed.cipherSha256Hex
        guard returnedHash == sealed.cipherSha256Hex else {
            throw BlossomMediaError.hashMismatch
        }

        let cleanName = URL(fileURLWithPath: fileName).lastPathComponent
        return EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: returnedURL.absoluteString,
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: mimeType,
            n: cleanName.isEmpty ? "media.\(mimeType.hasPrefix("audio/") ? "m4a" : "jpg")" : cleanName,
            s: plaintext.count
        )
    }

    /// Downloads an encrypted Blossom blob, verifies its ciphertext SHA-256,
    /// decrypts locally with AES-256-GCM, verifies its plaintext SHA-256, and
    /// caches the decrypted file for instant image preview or audio playback.
    func downloadAndDecryptBlob(
        _ descriptor: EncryptedRemoteMediaDescriptor
    ) async throws -> URL {
        let generation = panicGeneration
        let hashKey = descriptor.p.lowercased()
        let hashGeneration = cacheInvalidationGenerationByHash[hashKey] ?? 0
        if let cached = Self.cachedDecryptedFileURL(for: descriptor) {
            return cached
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard await dependencies.awaitTorReady() else {
            throw BlossomMediaError.torNotReady
        }
        guard isDownloadValid(panicGen: generation, hashKey: hashKey, hashGen: hashGeneration) else {
            throw CancellationError()
        }
        guard let url = NostrProtocol.validatedRemoteHTTPSURL(descriptor.u) else {
            throw BlossomMediaError.invalidServerURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 45

        let (ciphertext, statusCode) = try await dependencies.performRequest(request, Self.maxDownloadBytes)
        guard isDownloadValid(panicGen: generation, hashKey: hashKey, hashGen: hashGeneration) else {
            throw CancellationError()
        }
        guard (200...299).contains(statusCode) else {
            throw BlossomMediaError.uploadFailed(statusCode)
        }

        let plaintext = try await Task.detached(priority: .userInitiated) {
            try EncryptedRemoteMedia.open(ciphertext: ciphertext, descriptor: descriptor)
        }.value
        guard isDownloadValid(panicGen: generation, hashKey: hashKey, hashGen: hashGeneration) else {
            throw CancellationError()
        }

        if descriptor.isImage {
            let validImage = await Task.detached(priority: .userInitiated) {
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithData(plaintext as CFData, options) else {
                    return false
                }
                return ImageContainerValidator.validateDimensions(of: source) == nil
            }.value
            guard isDownloadValid(panicGen: generation, hashKey: hashKey, hashGen: hashGeneration) else {
                throw CancellationError()
            }
            guard validImage else {
                throw BlossomMediaError.invalidImage
            }
        }

        guard let localURL = Self.precacheDecryptedFile(plaintext: plaintext, descriptor: descriptor) else {
            throw BlossomMediaError.invalidResponse
        }
        return localURL
    }
}

/// Chunked, byte-bounded `URLSessionDataDelegate` reader for Blossom, Cashu, and
/// Push HTTP transfers. Replaces byte-by-byte `AsyncBytes` iteration with chunked
/// `Data` appends while enforcing `maximumBytes` before allocation and rejecting
/// non-HTTPS / private-host redirects.
final class BlossomChunkedHTTPReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias RedirectPolicy = @Sendable (_ originalRequest: URLRequest, _ newRequest: URLRequest) -> Bool

    /// Default redirect policy for clearnet Blossom transfers: only follow
    /// validated remote HTTPS redirects, refusing downgrades and private hosts.
    static let httpsOnlyRedirectPolicy: RedirectPolicy = { _, newRequest in
        guard let urlString = newRequest.url?.absoluteString else { return false }
        return NostrProtocol.validatedRemoteHTTPSURL(urlString) != nil
    }

    /// Tor-aware redirect policy for Cashu mints and Push gateways: permits
    /// validated remote HTTPS redirects as well as same-host HTTP `.onion`
    /// canonicalization redirects when Tor is enabled.
    static let torAwareRedirectPolicy: RedirectPolicy = { originalRequest, newRequest in
        guard let newURL = newRequest.url,
              let newHost = newURL.host?.lowercased(),
              !newHost.isEmpty else {
            return false
        }
        let allowOnion = NetworkActivationService.persistedTorPreference()
        guard CashuMintClient.validatedMintBaseURL(newURL.absoluteString, allowOnion: allowOnion) != nil else {
            return false
        }
        if newURL.scheme?.lowercased() == "http" {
            return newHost.hasSuffix(".onion")
                && originalRequest.url?.host?.lowercased() == newHost
        }
        return true
    }

    private let maximumBytes: Int
    private let originalRequest: URLRequest
    private let redirectPolicy: RedirectPolicy
    private let lock = NSLock()
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse?), Error>?
    private var settled = false
    private weak var task: URLSessionDataTask?

    private init(
        originalRequest: URLRequest,
        maximumBytes: Int,
        redirectPolicy: @escaping RedirectPolicy
    ) {
        self.originalRequest = originalRequest
        self.maximumBytes = maximumBytes
        self.redirectPolicy = redirectPolicy
    }

    static func fetch(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int,
        redirectPolicy: @escaping RedirectPolicy = BlossomChunkedHTTPReader.httpsOnlyRedirectPolicy
    ) async throws -> (Data, Int) {
        let (data, http) = try await fetchOptionalResponse(
            request: request,
            using: session,
            maximumBytes: maximumBytes,
            redirectPolicy: redirectPolicy
        )
        return (data, http?.statusCode ?? 0)
    }

    static func fetchHTTPResponse(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int,
        redirectPolicy: @escaping RedirectPolicy = BlossomChunkedHTTPReader.httpsOnlyRedirectPolicy
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, http) = try await fetchOptionalResponse(
            request: request,
            using: session,
            maximumBytes: maximumBytes,
            redirectPolicy: redirectPolicy
        )
        guard let http else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    private static func fetchOptionalResponse(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int,
        redirectPolicy: @escaping RedirectPolicy
    ) async throws -> (Data, HTTPURLResponse?) {
        let reader = BlossomChunkedHTTPReader(
            originalRequest: request,
            maximumBytes: maximumBytes,
            redirectPolicy: redirectPolicy
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dataTask = session.dataTask(with: request)
                reader.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private func start(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, HTTPURLResponse?), Error>) {
        lock.lock()
        if settled {
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()

        task.delegate = self
        task.resume()
    }

    private func cancel() {
        let activeTask: URLSessionDataTask?
        let pendingContinuation: CheckedContinuation<(Data, HTTPURLResponse?), Error>?
        lock.lock()
        activeTask = task
        if !settled {
            settled = true
            pendingContinuation = continuation
            continuation = nil
        } else {
            pendingContinuation = nil
        }
        lock.unlock()

        activeTask?.cancel()
        pendingContinuation?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<(Data, HTTPURLResponse?), Error>) {
        let pendingContinuation: CheckedContinuation<(Data, HTTPURLResponse?), Error>?
        lock.lock()
        guard !settled else {
            lock.unlock()
            return
        }
        settled = true
        pendingContinuation = continuation
        continuation = nil
        lock.unlock()

        pendingContinuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        _ = session
        _ = task
        _ = response
        if redirectPolicy(originalRequest, request) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        _ = session
        let http = response as? HTTPURLResponse
        let expected = http?.expectedContentLength ?? -1
        if expected > Int64(maximumBytes) {
            completionHandler(.cancel)
            finish(with: .failure(BlossomMediaError.payloadTooLarge))
            return
        }
        lock.lock()
        httpResponse = http
        if expected > 0 {
            buffer.reserveCapacity(Int(expected))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = session
        lock.lock()
        guard !settled else {
            lock.unlock()
            return
        }
        if buffer.count + data.count > maximumBytes {
            lock.unlock()
            dataTask.cancel()
            finish(with: .failure(BlossomMediaError.payloadTooLarge))
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        _ = session
        _ = task
        if let error {
            finish(with: .failure(error))
            return
        }
        lock.lock()
        let result = (buffer, httpResponse)
        lock.unlock()
        finish(with: .success(result))
    }
}
