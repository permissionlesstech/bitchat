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
#if os(macOS)
import CryptoKit
#endif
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
    case invalidAudio
    case payloadTooLarge
    case uploadFailed(Int)
    case downloadFailed(Int)
    case invalidResponse
    case hashMismatch
    case diskCacheDisabled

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
        case .invalidAudio:
            return "Could not process audio"
        case .payloadTooLarge:
            return "Media exceeds size limit"
        case .uploadFailed(let status):
            return "Upload failed (HTTP \(status))"
        case .downloadFailed(let status):
            return "Download failed (HTTP \(status))"
        case .invalidResponse:
            return "Invalid Blossom server response"
        case .hashMismatch:
            return "Downloaded media failed SHA-256 integrity check"
        case .diskCacheDisabled:
            return "Local media disk cache is disabled in Stealth/RAM-only mode"
        }
    }
}

struct BlossomMediaDependencies: Sendable {
    typealias PerformRequest = @Sendable (URLRequest, Int) async throws -> (Data, Int)
    typealias PerformIsolatedRequest = @Sendable (URLRequest, Int, TorURLSession.IsolationContext) async throws -> (Data, Int)

    var awaitTorReady: @Sendable () async -> Bool
    var isNetworkActivationAllowed: @MainActor @Sendable () -> Bool
    var performRequest: PerformRequest {
        didSet {
            // Keep legacy 2-arg test overrides working even if copied from a base
            // dependency value that previously set `performIsolatedRequest`.
            performIsolatedRequest = nil
        }
    }
    var performIsolatedRequest: PerformIsolatedRequest?
    var now: @Sendable () -> Date

    init(
        awaitTorReady: @escaping @Sendable () async -> Bool,
        isNetworkActivationAllowed: @escaping @MainActor @Sendable () -> Bool,
        performRequest: @escaping PerformRequest,
        performIsolatedRequest: PerformIsolatedRequest? = nil,
        now: @escaping @Sendable () -> Date
    ) {
        self.awaitTorReady = awaitTorReady
        self.isNetworkActivationAllowed = isNetworkActivationAllowed
        self.performRequest = performRequest
        self.performIsolatedRequest = performIsolatedRequest
        self.now = now
    }

    func executeRequest(
        _ request: URLRequest,
        maxBytes: Int,
        isolationContext: TorURLSession.IsolationContext
    ) async throws -> (Data, Int) {
        if let performIsolatedRequest {
            return try await performIsolatedRequest(request, maxBytes, isolationContext)
        }
        return try await performRequest(request, maxBytes)
    }

    static let live = makeLive(torURLSession: .shared)

    static func makeLive(torURLSession: TorURLSession) -> BlossomMediaDependencies {
        let performWithContext: PerformIsolatedRequest = { request, maxBytes, isolationContext in
            let isUnauthenticatedGet = (request.httpMethod ?? "GET").uppercased() == "GET"
                && request.value(forHTTPHeaderField: "Authorization") == nil
            do {
                let (data, http) = try await BoundedHTTPDataReader.fetchResponse(
                    request: request,
                    using: torURLSession,
                    context: isolationContext,
                    maximumBytes: maxBytes,
                    allowValidatedHTTPSRedirects: isUnauthenticatedGet
                )
                return (data, http.statusCode)
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                throw BlossomMediaError.payloadTooLarge
            } catch let error as URLError where error.code == .badServerResponse {
                throw BlossomMediaError.invalidResponse
            }
        }
        return BlossomMediaDependencies(
            awaitTorReady: {
                guard NetworkActivationService.persistedTorPreference() else { return true }
                guard await TorManager.shared.awaitReady() else { return false }
                return await MainActor.run { NetworkActivationService.shared.activationAllowed }
            },
            isNetworkActivationAllowed: {
                NetworkActivationService.shared.activationAllowed
            },
            performRequest: { request, maxBytes in
                try await performWithContext(request, maxBytes, .blossomPublicDownload)
            },
            performIsolatedRequest: performWithContext,
            now: { Date() }
        )
    }
}

/// Task-scoped cache directory override so parallel Swift Testing suites
/// exercising `clearEncryptedRemoteMediaCache()` never wipe sibling tests.
nonisolated enum BlossomMediaCacheTestScope {
    @TaskLocal static var directoryOverride: URL?
}

@MainActor
final class BlossomMediaService {
    static let shared = BlossomMediaService()

    nonisolated static let defaultServerURLString = "https://blossom.primal.net"
    /// Public BUD-02 Blossom servers verified to accept opaque
    /// `application/octet-stream` AES-256-GCM ciphertext blobs.
    /// (`blossom.primal.net` rejects `application/octet-stream` with HTTP 415.)
    nonisolated static let defaultEncryptedBlobServerURLStrings: [String] = [
        "https://nostr.download",
        "https://blossom.ditto.pub",
        "https://blossom.yakihonne.com",
        "https://blossom.data.haus"
    ]
    nonisolated static let defaultPublicMediaServerURLStrings: [String] = [
        defaultServerURLString,
        "https://nostr.download",
        "https://blossom.ditto.pub",
        "https://blossom.yakihonne.com"
    ]
    nonisolated static let serverURLKey = "bitchat.blossom.serverURL"
    nonisolated static let maxUploadDimension: CGFloat = 1_024
    nonisolated static let maxUploadBytes = 512 * 1024
    nonisolated static let maxDownloadBytes = 4 * 1024 * 1024
    nonisolated static let hostFailureCooldownSeconds: TimeInterval = 5 * 60
    private static let authExpirySeconds: TimeInterval = 5 * 60

    private struct HostCooldownKey: Hashable {
        // periphery:ignore - read only via the synthesized Hashable
        let host: String
        // periphery:ignore - read only via the synthesized Hashable
        let contentType: String
    }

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

    private final class LockedCacheState: @unchecked Sendable {
        private struct ActiveDownload {
            let scope: String
            let hashKey: String
            let fileKey: String?
            /// An outgoing send has no descriptor until its upload finishes, so
            /// no hash or file invalidation can match it, and its media is not
            /// in history yet, so a prune skips it. Only a wipe of its scope
            /// drops it.
            var isOutgoingSend = false
        }

        private let lock = NSLock()
        private var nextToken: UInt64 = 1
        private var activeDownloads: [UInt64: ActiveDownload] = [:]

        func beginDownload(scope: String, hashKey: String, fileKey: String?) -> UInt64 {
            begin(ActiveDownload(scope: scope, hashKey: hashKey, fileKey: fileKey))
        }

        func beginOutgoingSend(scope: String) -> UInt64 {
            begin(ActiveDownload(scope: scope, hashKey: "", fileKey: nil, isOutgoingSend: true))
        }

        private func begin(_ entry: ActiveDownload) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            let token = nextToken
            nextToken &+= 1
            if nextToken == 0 {
                nextToken = 1
            }
            activeDownloads[token] = entry
            return token
        }

        func endDownload(token: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            activeDownloads.removeValue(forKey: token)
        }

        func isCurrent(token: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return activeDownloads[token] != nil
        }

        func performWipe(scope: String, operation: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            for (token, entry) in activeDownloads where entry.scope == scope {
                activeDownloads.removeValue(forKey: token)
            }
            operation()
        }

        func performHashInvalidation(scope: String, hashKey: String, operation: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            for (token, entry) in activeDownloads where entry.scope == scope && entry.hashKey == hashKey {
                activeDownloads.removeValue(forKey: token)
            }
            operation()
        }

        func performFileInvalidation(scope: String, fileKey: String, operation: () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            for (token, entry) in activeDownloads where entry.scope == scope && entry.fileKey == fileKey {
                activeDownloads.removeValue(forKey: token)
            }
            operation()
        }

        func performPrune(
            scope: String,
            retainingCacheKeys: Set<String>,
            retainingFileNames: Set<String>?,
            operation: () -> Void
        ) {
            lock.lock()
            defer { lock.unlock() }
            for (token, entry) in activeDownloads where entry.scope == scope && !entry.isOutgoingSend {
                let isRetained: Bool
                if let retainingFileNames {
                    isRetained = entry.fileKey.map { retainingFileNames.contains($0) } ?? false
                } else {
                    isRetained = retainingCacheKeys.contains(entry.hashKey)
                }
                if !isRetained {
                    activeDownloads.removeValue(forKey: token)
                }
            }
            operation()
        }

        func performStoreIfCurrent<T>(token: UInt64, operation: () -> T) -> T? {
            lock.lock()
            defer { lock.unlock() }
            guard activeDownloads[token] != nil else {
                return nil
            }
            return operation()
        }
    }

    private final class LockedLegacySweepState: @unchecked Sendable {
        private let lock = NSLock()
        private var sweptScopes: Set<String> = []
        private var wipeGenerations: [String: UInt64] = [:]

        func hasSwept(scope: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return sweptScopes.contains(scope)
        }

        func markSwept(scope: String) {
            lock.lock()
            defer { lock.unlock() }
            sweptScopes.insert(scope)
        }

        /// Called when a wipe starts, before it removes any file.
        func reset(scope: String) {
            lock.lock()
            defer { lock.unlock() }
            sweptScopes.remove(scope)
            wipeGenerations[scope, default: 0] &+= 1
        }

        func wipeGeneration(scope: String) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return wipeGenerations[scope, default: 0]
        }
    }

    private nonisolated static let cacheState = LockedCacheState()
    private nonisolated static let legacySweepState = LockedLegacySweepState()

    private nonisolated static func cacheScopeKey() -> String {
        if TestEnvironment.isRunningTests, let override = BlossomMediaCacheTestScope.directoryOverride {
            return ImageDownsampler.canonicalFileURL(for: override).path
        }
        return ""
    }

    private let cache = VerifiedImageCache()
    private var panicGeneration: UInt64 = 0
    private var failedHostCooldownUntil: [HostCooldownKey: Date] = [:]
    private var lastCooldownObservationAt: Date?
    private let defaults: UserDefaults
    private let dependencies: BlossomMediaDependencies

    init(
        defaults: UserDefaults = .standard,
        dependencies: BlossomMediaDependencies = .live
    ) {
        self.defaults = defaults
        self.dependencies = dependencies
        Self.purgeLegacyDecryptedCacheFilesIfNeeded()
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

    private func resolveUploadTarget(
        defaultServerURLStrings: [String]
    ) throws -> (urls: [URL], isCustomServer: Bool) {
        if let rawValue = defaults.object(forKey: Self.serverURLKey) {
            let rawString: String?
            if let stringValue = rawValue as? String {
                rawString = stringValue
            } else if let urlValue = rawValue as? URL {
                rawString = urlValue.absoluteString
            } else {
                throw BlossomMediaError.invalidServerURL
            }
            if let configured = rawString?.trimmedOrNilIfEmpty {
                guard let baseURL = NostrProtocol.validatedRemoteHTTPSURL(configured) else {
                    throw BlossomMediaError.invalidServerURL
                }
                return ([baseURL], true)
            }
        }
        let candidates = defaultServerURLStrings.compactMap { NostrProtocol.validatedRemoteHTTPSURL($0) }
        guard !candidates.isEmpty else {
            throw BlossomMediaError.invalidServerURL
        }
        return (candidates, false)
    }

    private func observeCooldownClock(_ now: Date) {
        if let lastObserved = lastCooldownObservationAt, now < lastObserved {
            failedHostCooldownUntil.removeAll(keepingCapacity: true)
        }
        lastCooldownObservationAt = now
    }

    private func isHostCooledDown(_ baseURL: URL, contentType: String, now: Date) -> Bool {
        guard let host = baseURL.host?.lowercased() else { return false }
        let key = HostCooldownKey(host: host, contentType: contentType)
        guard let until = failedHostCooldownUntil[key] else { return false }
        let remaining = until.timeIntervalSince(now)
        if remaining <= 0 || remaining > Self.hostFailureCooldownSeconds {
            failedHostCooldownUntil.removeValue(forKey: key)
            return false
        }
        return true
    }

    private func performBlossomUpload(
        body: Data,
        sha256Hex: String,
        contentType: String,
        timeoutInterval: TimeInterval,
        isolationContext: TorURLSession.IsolationContext,
        makeSenderIdentity: () throws -> NostrIdentity,
        candidateBaseURLs: [URL],
        isCustomServer: Bool,
        expectedPanicGeneration generation: UInt64
    ) async throws -> URL {
        var remainingCandidates = candidateBaseURLs
        var lastError: Error?
        while !remainingCandidates.isEmpty {
            guard panicGeneration == generation, !Task.isCancelled else {
                throw CancellationError()
            }
            guard dependencies.isNetworkActivationAllowed() else {
                throw BlossomMediaError.networkDisabled
            }

            let attemptNow = dependencies.now()
            observeCooldownClock(attemptNow)
            let nextIndex: Int
            if isCustomServer || remainingCandidates.count == 1 {
                nextIndex = 0
            } else {
                nextIndex = remainingCandidates.firstIndex(where: {
                    !isHostCooledDown($0, contentType: contentType, now: attemptNow)
                }) ?? 0
            }
            let baseURL = remainingCandidates.remove(at: nextIndex)

            let attemptIdentity = try makeSenderIdentity()
            let authEvent = try NostrProtocol.createBlossomUploadAuthEvent(
                sha256Hex: sha256Hex,
                expiration: attemptNow.addingTimeInterval(Self.authExpirySeconds),
                senderIdentity: attemptIdentity,
                createdAt: attemptNow
            )
            let authJSON = try authEvent.jsonString()
            let authHeader = "Nostr " + Data(authJSON.utf8).base64EncodedString()

            let uploadURL = baseURL.appendingPathComponent("upload")
            var request = URLRequest(url: uploadURL)
            request.httpMethod = "PUT"
            request.httpBody = body
            request.timeoutInterval = timeoutInterval
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")

            do {
                let (responseData, statusCode) = try await dependencies.executeRequest(
                    request,
                    maxBytes: 64 * 1024,
                    isolationContext: isolationContext
                )
                guard panicGeneration == generation, !Task.isCancelled else {
                    throw CancellationError()
                }
                guard dependencies.isNetworkActivationAllowed() else {
                    throw BlossomMediaError.networkDisabled
                }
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
                if !isCustomServer, let host = baseURL.host?.lowercased() {
                    failedHostCooldownUntil.removeValue(
                        forKey: HostCooldownKey(host: host, contentType: contentType)
                    )
                }
                return returnedURL
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch BlossomMediaError.networkDisabled {
                throw BlossomMediaError.networkDisabled
            } catch {
                guard panicGeneration == generation, !Task.isCancelled else {
                    throw CancellationError()
                }
                guard dependencies.isNetworkActivationAllowed() else {
                    throw BlossomMediaError.networkDisabled
                }
                if !isCustomServer, let host = baseURL.host?.lowercased() {
                    let failureNow = dependencies.now()
                    observeCooldownClock(failureNow)
                    failedHostCooldownUntil[HostCooldownKey(host: host, contentType: contentType)] =
                        failureNow.addingTimeInterval(Self.hostFailureCooldownSeconds)
                }
                lastError = error
                if !remainingCandidates.isEmpty {
                    SecureLogger.warning(
                        "Blossom upload failed on \(baseURL.host ?? "server") (\(error.localizedDescription)); trying fallback server",
                        category: .media
                    )
                }
            }
        }
        throw lastError ?? BlossomMediaError.invalidServerURL
    }

    /// Uploads EXIF-stripped JPEG bytes to the configured Blossom server using
    /// a signed BUD-02 kind-24242 auth header over Tor (fail-closed when Tor is on).
    func uploadImage(
        rawData: Data,
        senderIdentity: NostrIdentity
    ) async throws -> NostrProtocol.MediaAttachment {
        let generation = panicGeneration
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
            defaultServerURLStrings: Self.defaultPublicMediaServerURLStrings
        )
        guard let processed = await Task.detached(priority: .userInitiated, operation: {
            Self.stripMetadataAndCompressJPEG(from: rawData)
        }).value else {
            throw BlossomMediaError.invalidImage
        }
        guard panicGeneration == generation else {
            throw CancellationError()
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        let target = try resolveUploadTarget(
            defaultServerURLStrings: Self.defaultPublicMediaServerURLStrings
        )

        let sha256Hex = processed.jpegData.sha256Fingerprint()
        let returnedURL = try await performBlossomUpload(
            body: processed.jpegData,
            sha256Hex: sha256Hex,
            contentType: "image/jpeg",
            timeoutInterval: 30,
            isolationContext: .blossomPublicUpload,
            makeSenderIdentity: { senderIdentity },
            candidateBaseURLs: target.urls,
            isCustomServer: target.isCustomServer,
            expectedPanicGeneration: generation
        )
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
        let wipeGen = panicGeneration

        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard await dependencies.awaitTorReady() else {
            throw BlossomMediaError.torNotReady
        }
        guard panicGeneration == wipeGen else {
            throw CancellationError()
        }
        guard dependencies.isNetworkActivationAllowed() else {
            throw BlossomMediaError.networkDisabled
        }
        guard NostrProtocol.validatedRemoteHTTPSURL(attachment.url.absoluteString) != nil else {
            throw BlossomMediaError.invalidServerURL
        }

        var request = URLRequest(url: attachment.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30

        let (data, statusCode) = try await dependencies.executeRequest(
            request,
            maxBytes: Self.maxDownloadBytes,
            isolationContext: .blossomPublicDownload
        )
        guard panicGeneration == wipeGen else {
            throw CancellationError()
        }
        guard (200...299).contains(statusCode) else {
            throw BlossomMediaError.downloadFailed(statusCode)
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
    /// Blossom server preference. Returns `true` only when the decrypted
    /// on-disk cache directory is confirmed absent.
    @discardableResult
    func resetForPanic() -> Bool {
        panicGeneration &+= 1
        failedHostCooldownUntil.removeAll(keepingCapacity: false)
        lastCooldownObservationAt = nil
        cache.reset()
        defaults.removeObject(forKey: Self.serverURLKey)
        return invalidateAndClearEncryptedRemoteMediaCache()
    }

    // MARK: - End-to-End Encrypted Remote Media (1:1 DMs & Groups)

    nonisolated static let maxEncryptedMediaBytes = EncryptedRemoteMedia.maxPlaintextBytes
    nonisolated static let maxEncryptedMediaCacheTotalBytes = 50 * 1024 * 1024

    /// Bounded RAM-only cache for decrypted media in Stealth Mode and
    /// `DisappearingTimer.ephemeral` (`duration == 0`) conversations so
    /// plaintext bytes never touch `Library/Caches/bitchat-encrypted-media/`.
    private final class EphemeralDecryptedMediaCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (data: Data, insertedAt: Date)] = [:]
        private var totalBytes = 0
        private let maxEntries = 16
        private let maxTotalBytes = 16 * 1024 * 1024

        func lookup(_ key: String) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]?.data
        }

        func store(_ data: Data, for key: String) {
            guard !data.isEmpty, data.count <= maxTotalBytes else { return }
            lock.lock()
            defer { lock.unlock() }
            if let prior = entries.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - prior.data.count)
            }
            while (!entries.isEmpty && entries.count >= maxEntries)
                    || (totalBytes + data.count > maxTotalBytes && !entries.isEmpty) {
                guard let oldestKey = entries.min(by: { $0.value.insertedAt < $1.value.insertedAt })?.key,
                      let evicted = entries.removeValue(forKey: oldestKey) else {
                    break
                }
                totalBytes = max(0, totalBytes - evicted.data.count)
            }
            entries[key] = (data, Date())
            totalBytes += data.count
        }

        func remove(_ key: String) {
            lock.lock()
            defer { lock.unlock() }
            if let removed = entries.removeValue(forKey: key) {
                totalBytes = max(0, totalBytes - removed.data.count)
            }
        }

        func retainOnly(_ retainedKeys: Set<String>) {
            lock.lock()
            defer { lock.unlock() }
            for key in Array(entries.keys) where !retainedKeys.contains(key) {
                if let removed = entries.removeValue(forKey: key) {
                    totalBytes = max(0, totalBytes - removed.data.count)
                }
            }
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll()
            totalBytes = 0
        }
    }

    private nonisolated static let ephemeralPlaintextCache = EphemeralDecryptedMediaCache()

    #if os(macOS)
    /// 6-byte header prepended to ChaChaPoly-sealed macOS media cache files so
    /// encrypted cache entries are unambiguously distinguished from regular files.
    nonisolated static let macOSCacheMagic = Data("BCBM1\0".utf8)
    private nonisolated static let macOSCacheKeyName = "blossomMediaCacheKey"

    enum EncryptedCacheReadResult {
        case notEncryptedCache
        case decrypted(Data)
        case unreadable
    }

    /// Thread-safe Keychain-backed 256-bit ChaChaPoly key store encrypting
    /// cached private Blossom media at rest on macOS. Keyed by cache scope so
    /// isolated test directories never collide while production (`scope == ""`)
    /// uses Keychain account `identity_blossomMediaCacheKey`.
    private final class MacOSCacheKeyStore: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedKeysByScope: [String: SymmetricKey] = [:]

        private static func keychainAccount(for scope: String) -> String {
            guard !scope.isEmpty else { return macOSCacheKeyName }
            return "\(macOSCacheKeyName).\(Data(scope.utf8).sha256Fingerprint().prefix(16))"
        }

        func resolveExistingKey(scope: String) -> SymmetricKey? {
            lock.lock()
            defer { lock.unlock() }
            if let cached = cachedKeysByScope[scope] {
                return cached
            }
            let account = Self.keychainAccount(for: scope)
            guard case .success(let keyData) = KeychainManager.makeDefault().getIdentityKeyWithResult(forKey: account),
                  keyData.count == 32 else {
                return nil
            }
            let key = SymmetricKey(data: keyData)
            cachedKeysByScope[scope] = key
            return key
        }

        func resolveOrCreateKey(scope: String) -> SymmetricKey? {
            lock.lock()
            defer { lock.unlock() }
            if let cached = cachedKeysByScope[scope] {
                return cached
            }
            let account = Self.keychainAccount(for: scope)
            let keychain = KeychainManager.makeDefault()
            switch keychain.getIdentityKeyWithResult(forKey: account) {
            case .success(let keyData) where keyData.count == 32:
                let key = SymmetricKey(data: keyData)
                cachedKeysByScope[scope] = key
                return key
            case .success, .itemNotFound:
                let newKey = SymmetricKey(size: .bits256)
                var raw = newKey.withUnsafeBytes { Data($0) }
                defer {
                    raw.withUnsafeMutableBytes { buf in
                        if let base = buf.baseAddress, buf.count > 0 {
                            _ = memset_s(base, buf.count, 0, buf.count)
                        }
                    }
                    raw = Data()
                }
                guard keychain.saveIdentityKey(raw, forKey: account) else {
                    SecureLogger.error("Failed to save macOS Blossom media cache key in keychain", category: .security)
                    return nil
                }
                cachedKeysByScope[scope] = newKey
                return newKey
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                SecureLogger.warning("macOS Blossom media cache key unavailable; refusing plaintext cache write", category: .security)
                return nil
            }
        }

        func wipe(scope: String) {
            lock.lock()
            defer { lock.unlock() }
            cachedKeysByScope.removeValue(forKey: scope)
            let account = Self.keychainAccount(for: scope)
            _ = KeychainManager.makeDefault().deleteIdentityKey(forKey: account)
        }
    }

    private nonisolated static let macOSCacheKeyStore = MacOSCacheKeyStore()

    private nonisolated static func macOSCacheAAD(for fileName: String) -> Data {
        Data("bitchat.blossom-media-cache.v1|\(fileName.lowercased())".utf8)
    }

    private nonisolated static func cacheScopeForURL(_ url: URL) -> String {
        let activeScope = cacheScopeKey()
        if !activeScope.isEmpty {
            return activeScope
        }
        if TestEnvironment.isRunningTests {
            let parentPath = ImageDownsampler.canonicalFileURL(for: url.deletingLastPathComponent()).path
            if let defaultDir = try? rawDefaultEncryptedMediaCacheDirectory(create: false),
               parentPath == ImageDownsampler.canonicalFileURL(for: defaultDir).path {
                return ""
            }
            return parentPath
        }
        return ""
    }
    #endif

    nonisolated static let decryptedCacheFilenamePrefix = "v2-"

    /// Derives a 64-character hex cache key binding ciphertext digest (`h`),
    /// plaintext digest (`p`), and decryption key (`k`) via SHA-256 so a
    /// descriptor lacking the true key/ciphertext cannot hit another chat's
    /// cached plaintext, while never exposing raw key bytes in filenames.
    nonisolated static func decryptedCacheKey(for descriptor: EncryptedRemoteMediaDescriptor) -> String? {
        let h = descriptor.h.lowercased()
        let p = descriptor.p.lowercased()
        guard h.count == 64, h.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              p.count == 64, p.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              !descriptor.k.isEmpty else {
            return nil
        }
        return Data("\(h)|\(p)|\(descriptor.k)".utf8).sha256Fingerprint()
    }

    nonisolated static func cachedEphemeralPlaintext(for descriptor: EncryptedRemoteMediaDescriptor) -> Data? {
        guard let cacheKey = decryptedCacheKey(for: descriptor) else { return nil }
        return ephemeralPlaintextCache.lookup(cacheKey)
    }

    nonisolated static func clearEphemeralPlaintext(for descriptor: EncryptedRemoteMediaDescriptor) {
        guard let cacheKey = decryptedCacheKey(for: descriptor) else { return }
        ephemeralPlaintextCache.remove(cacheKey)
    }

    nonisolated static func decodeInMemoryImage(
        from data: Data,
        maxPixelSize: Int = ImageDownsampler.inlineMaxPixelSize
    ) -> ImageDownsampler.PlatformImage? {
        guard let decoded = decodeDownsampledCGImage(from: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        #if os(iOS)
        return UIImage(cgImage: decoded.cgImage)
        #else
        return NSImage(
            cgImage: decoded.cgImage,
            size: NSSize(width: decoded.cgImage.width, height: decoded.cgImage.height)
        )
        #endif
    }

    nonisolated private static func rawDefaultEncryptedMediaCacheDirectory(create: Bool) throws -> URL {
        let base = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: create
        )
        let dir = base.appendingPathComponent("bitchat-encrypted-media", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            #if os(macOS)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            #endif
        }
        return dir
    }

    nonisolated private static func rawEncryptedMediaCacheDirectory(create: Bool) throws -> URL {
        if TestEnvironment.isRunningTests, let override = BlossomMediaCacheTestScope.directoryOverride {
            if create {
                try FileManager.default.createDirectory(at: override, withIntermediateDirectories: true)
            }
            return override
        }
        return try rawDefaultEncryptedMediaCacheDirectory(create: create)
    }

    nonisolated static func encryptedMediaCacheDirectory(create: Bool) throws -> URL {
        let dir = try rawEncryptedMediaCacheDirectory(create: create)
        purgeLegacyDecryptedCacheFilesIfNeeded(in: dir)
        return dir
    }

    /// One-time per-scope upgrade sweep removing pre-upgrade `<p>.<ext>`
    /// decrypted cache files (anything lacking the `v2-` prefix) so orphaned
    /// plaintext attachments from earlier versions are not left behind on disk.
    /// On macOS it also seals the plaintext `v2-` files of versions 2.2.0 to
    /// 2.2.3, because their Blossom blob may no longer be available.
    nonisolated static func purgeLegacyDecryptedCacheFilesIfNeeded() {
        guard let dir = try? rawEncryptedMediaCacheDirectory(create: false) else { return }
        purgeLegacyDecryptedCacheFilesIfNeeded(in: dir)
    }

    nonisolated private static func purgeLegacyDecryptedCacheFilesIfNeeded(in dir: URL) {
        let scope = cacheScopeKey()
        guard !legacySweepState.hasSwept(scope: scope) else { return }
        #if os(macOS)
        let wipeGeneration = legacySweepState.wipeGeneration(scope: scope)
        #endif
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return
        }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        var sweptAll = true
        for url in urls {
            if url.lastPathComponent.hasPrefix(decryptedCacheFilenamePrefix) {
                #if os(macOS)
                if !sealPlaintextCacheFile(at: url, scope: scope, wipeGeneration: wipeGeneration) {
                    sweptAll = false
                }
                #endif
                continue
            }
            let purgeTargets = decodedCachePurgeTargets(for: url, in: dir)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                purgeDecodedCaches(targets: purgeTargets)
            } else {
                sweptAll = false
            }
        }
        // Not marked after a failure, so a later cache access tries again.
        if sweptAll {
            legacySweepState.markSwept(scope: scope)
        }
    }

    #if os(macOS)
    /// Replaces a plaintext `v2-` cache file with its sealed form. Returns
    /// `false` when the file is still plaintext on disk.
    nonisolated private static func sealPlaintextCacheFile(
        at url: URL,
        scope: String,
        wipeGeneration: UInt64
    ) -> Bool {
        do {
            // One handle for both reads, so a file that another thread seals in
            // between is never sealed twice.
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let header = try handle.read(upToCount: macOSCacheMagic.count) ?? Data()
            guard header != macOSCacheMagic else { return true }
            let plaintext = header + (try handle.readToEnd() ?? Data())
            guard let key = macOSCacheKeyStore.resolveOrCreateKey(scope: scope) else { return false }
            // The cache cap evicts the oldest file first, so the date must stay.
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            try writeSealedCacheFile(plaintext, to: url, key: key)
            if let modified {
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            }
        } catch {
            return AppSupportFileStore.isMissingFileError(error)
        }
        // A wipe that ran meanwhile must not get this file back.
        if legacySweepState.wipeGeneration(scope: scope) != wipeGeneration {
            try? FileManager.default.removeItem(at: url)
        }
        return true
    }

    nonisolated private static func writeSealedCacheFile(_ plaintext: Data, to url: URL, key: SymmetricKey) throws {
        let sealed = try ChaChaPoly.seal(
            plaintext,
            using: key,
            authenticating: macOSCacheAAD(for: url.lastPathComponent)
        )
        var envelope = Data(capacity: macOSCacheMagic.count + sealed.combined.count)
        envelope.append(macOSCacheMagic)
        envelope.append(sealed.combined)
        try envelope.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    #endif

    /// Returns the lowercased extension-qualified cache filename (`v2-<key>.<ext>`)
    /// matching `expectedDecryptedFileURL(for:createDirectory:false)?.lastPathComponent`.
    nonisolated static func decryptedCacheFileName(for descriptor: EncryptedRemoteMediaDescriptor) -> String? {
        guard let cacheKey = decryptedCacheKey(for: descriptor) else { return nil }
        return "\(decryptedCacheFilenamePrefix)\(cacheKey).\(descriptor.safeFileExtension)".lowercased()
    }

    nonisolated private static func pruneDecryptedCache(
        retainingCacheKeys: Set<String>,
        retainingFileNames: Set<String>?
    ) {
        let scope = cacheScopeKey()
        let retainedKeys = Set(retainingCacheKeys.map { $0.lowercased() })
        let retainedFiles = retainingFileNames.map { Set($0.map { $0.lowercased() }) }
        cacheState.performPrune(
            scope: scope,
            retainingCacheKeys: retainedKeys,
            retainingFileNames: retainedFiles
        ) {
            ephemeralPlaintextCache.retainOnly(retainedKeys)
            guard let dir = try? rawEncryptedMediaCacheDirectory(create: false) else { return }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return
            }
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in urls {
                let fileName = url.lastPathComponent.lowercased()
                if fileName.hasPrefix(decryptedCacheFilenamePrefix) {
                    if let retainedFiles {
                        guard !retainedFiles.contains(fileName) else { continue }
                    } else {
                        let stem = url.deletingPathExtension().lastPathComponent
                        let cacheKey = String(stem.dropFirst(decryptedCacheFilenamePrefix.count)).lowercased()
                        guard !retainedKeys.contains(cacheKey) else { continue }
                    }
                }
                removeDecryptedFile(url, in: dir)
            }
        }
    }

    /// Prunes decrypted cache files on disk, removing all legacy non-`v2-`
    /// files and any `v2-<cacheKey>.<ext>` files whose key is not in
    /// `survivingCacheKeys`.
    nonisolated static func pruneDecryptedCache(retaining survivingCacheKeys: Set<String>) {
        pruneDecryptedCache(
            retainingCacheKeys: survivingCacheKeys,
            retainingFileNames: nil
        )
    }

    /// Deletes on-disk decrypted Blossom cache files not referenced by any
    /// descriptor in `descriptors`, fencing in-flight downloads for pruned
    /// entries (both per filename and per cache key when unshared) and purging
    /// decoded image/waveform caches after unlinking.
    nonisolated static func pruneEncryptedRemoteMediaCache(
        retaining descriptors: [EncryptedRemoteMediaDescriptor]
    ) {
        pruneDecryptedCache(
            retainingCacheKeys: Set(descriptors.compactMap { decryptedCacheKey(for: $0) }),
            retainingFileNames: Set(descriptors.compactMap { decryptedCacheFileName(for: $0) })
        )
    }

    nonisolated private static func expectedDecryptedFileURL(
        for descriptor: EncryptedRemoteMediaDescriptor,
        createDirectory: Bool
    ) -> URL? {
        guard let dir = try? encryptedMediaCacheDirectory(create: createDirectory),
              let cacheKey = decryptedCacheKey(for: descriptor) else { return nil }
        return dir.appendingPathComponent("\(decryptedCacheFilenamePrefix)\(cacheKey).\(descriptor.safeFileExtension)")
    }

    nonisolated private static func legacyDecryptedFileURL(
        for descriptor: EncryptedRemoteMediaDescriptor,
        in dir: URL
    ) -> URL? {
        let legacyKey = descriptor.p.lowercased()
        guard legacyKey.count == 64, legacyKey.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        return dir.appendingPathComponent("\(legacyKey).\(descriptor.safeFileExtension)")
    }

    nonisolated static func cachedDecryptedFileURL(for descriptor: EncryptedRemoteMediaDescriptor) -> URL? {
        guard let url = expectedDecryptedFileURL(for: descriptor, createDirectory: false) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Reads plaintext bytes from a cached private Blossom media file, decrypting
    /// the ChaChaPoly-sealed envelope at rest on macOS.
    nonisolated static func readCachedDecryptedData(at url: URL) -> Data? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        #if os(macOS)
        guard raw.starts(with: macOSCacheMagic) else { return nil }
        let scope = cacheScopeForURL(url)
        guard let key = macOSCacheKeyStore.resolveExistingKey(scope: scope) else { return nil }
        let payload = raw.dropFirst(macOSCacheMagic.count)
        do {
            let box = try ChaChaPoly.SealedBox(combined: payload)
            return try ChaChaPoly.open(
                box,
                using: key,
                authenticating: macOSCacheAAD(for: url.lastPathComponent)
            )
        } catch {
            return nil
        }
        #else
        return raw
        #endif
    }

    #if os(macOS)
    /// Inspects a file URL for macOS ChaChaPoly-sealed Blossom cache entries so
    /// `ImageDownsampler` and `ImagePreviewView` decrypt cached private media in
    /// RAM while passing ordinary local files through untouched.
    nonisolated static func encryptedCachePayload(at url: URL) -> EncryptedCacheReadResult {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return .notEncryptedCache
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: macOSCacheMagic.count),
              header == macOSCacheMagic else {
            return .notEncryptedCache
        }
        guard let plaintext = readCachedDecryptedData(at: url) else {
            return .unreadable
        }
        return .decrypted(plaintext)
    }
    #endif

    /// A claim on the decrypted-media cache for media the user is sending.
    /// Take it before the upload starts, and release it when the send ends.
    /// A wipe or RAM-only clear that runs during the upload drops the claim,
    /// so the plaintext write after the upload stores nothing.
    struct OutgoingMediaCacheClaim: Sendable {
        fileprivate let token: UInt64
    }

    func claimCacheForOutgoingMedia() -> OutgoingMediaCacheClaim {
        OutgoingMediaCacheClaim(token: Self.cacheState.beginOutgoingSend(scope: Self.cacheScopeKey()))
    }

    func releaseCacheClaim(_ claim: OutgoingMediaCacheClaim) {
        Self.cacheState.endDownload(token: claim.token)
    }

    /// Caches the plaintext of media the user just sent, unless a wipe or
    /// RAM-only clear dropped `claim` while the upload was in flight.
    @discardableResult
    func precacheDecryptedFile(
        plaintext: Data,
        descriptor: EncryptedRemoteMediaDescriptor,
        allowDiskCache: Bool = true,
        claim: OutgoingMediaCacheClaim
    ) -> URL? {
        let stored = Self.cacheState.performStoreIfCurrent(token: claim.token) {
            Self.precacheDecryptedFile(
                plaintext: plaintext,
                descriptor: descriptor,
                defaults: defaults,
                allowDiskCache: allowDiskCache
            )
        }
        return stored ?? nil
    }

    nonisolated static func precacheDecryptedFile(
        plaintext: Data,
        descriptor: EncryptedRemoteMediaDescriptor,
        defaults: UserDefaults = .standard,
        allowDiskCache: Bool = true
    ) -> URL? {
        guard let cacheKey = decryptedCacheKey(for: descriptor) else { return nil }
        guard allowDiskCache, PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) else {
            ephemeralPlaintextCache.store(plaintext, for: cacheKey)
            return nil
        }
        guard let target = expectedDecryptedFileURL(for: descriptor, createDirectory: true) else { return nil }
        let dir = target.deletingLastPathComponent()
        do {
            #if os(iOS)
            try plaintext.write(to: target, options: [.atomic, .completeFileProtection])
            #else
            let scope = cacheScopeKey()
            guard let key = macOSCacheKeyStore.resolveOrCreateKey(scope: scope) else {
                return nil
            }
            try writeSealedCacheFile(plaintext, to: target, key: key)
            #endif
            enforceEncryptedMediaCacheCap(in: dir, preserving: target)
            return target
        } catch {
            return nil
        }
    }

    nonisolated private static func enforceEncryptedMediaCacheCap(in dir: URL, preserving keepURL: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(url: URL, size: Int, mtime: Date)] = []
        var totalBytes = 0
        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = vals?.fileSize ?? 0
            let mtime = vals?.contentModificationDate ?? .distantPast
            totalBytes += size
            entries.append((url, size, mtime))
        }
        guard totalBytes > maxEncryptedMediaCacheTotalBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        let keepCanonical = ImageDownsampler.canonicalFileURL(for: keepURL)
        for entry in entries where totalBytes > maxEncryptedMediaCacheTotalBytes {
            if ImageDownsampler.canonicalFileURL(for: entry.url) == keepCanonical { continue }
            let purgeTargets = decodedCachePurgeTargets(for: entry.url, in: dir)
            if (try? fm.removeItem(at: entry.url)) != nil {
                purgeDecodedCaches(targets: purgeTargets)
                totalBytes -= entry.size
            }
        }
    }

    nonisolated private static func decodedCachePurgeTargets(for fileURL: URL, in dir: URL? = nil) -> [URL] {
        var candidates: [URL] = [
            ImageDownsampler.canonicalFileURL(for: fileURL),
            fileURL.standardizedFileURL
        ]
        if let dir {
            let alias = dir.appendingPathComponent(fileURL.lastPathComponent)
            candidates.append(ImageDownsampler.canonicalFileURL(for: alias))
            candidates.append(alias.standardizedFileURL)
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.path).inserted }
    }

    nonisolated private static func purgeDecodedCaches(targets: [URL]) {
        for target in targets {
            ImageDownsampler.purge(url: target)
            WaveformCache.shared.purge(url: target)
        }
    }

    nonisolated private static func removeDecryptedFile(_ url: URL, in dir: URL) {
        let purgeTargets = decodedCachePurgeTargets(for: url, in: dir)
        guard (try? FileManager.default.removeItem(at: url)) != nil else { return }
        purgeDecodedCaches(targets: purgeTargets)
    }

    nonisolated private static func removeCandidateDecryptedFiles(
        for descriptor: EncryptedRemoteMediaDescriptor,
        cacheKey: String,
        in dir: URL
    ) {
        let v2URL = dir.appendingPathComponent("\(decryptedCacheFilenamePrefix)\(cacheKey).\(descriptor.safeFileExtension)")
        var candidateURLs = [v2URL]
        if let legacyURL = legacyDecryptedFileURL(for: descriptor, in: dir) {
            candidateURLs.append(legacyURL)
        }
        var seenPaths = Set<String>()
        var purgeTargets: [URL] = []
        for url in candidateURLs {
            for target in decodedCachePurgeTargets(for: url, in: dir)
            where seenPaths.insert(target.path).inserted {
                purgeTargets.append(target)
            }
            try? FileManager.default.removeItem(at: url)
        }
        purgeDecodedCaches(targets: purgeTargets)
    }

    @discardableResult
    nonisolated static func clearEncryptedRemoteMediaCache() -> Bool {
        let scope = cacheScopeKey()
        var removed = true
        cacheState.performWipe(scope: scope) {
            ephemeralPlaintextCache.reset()
            legacySweepState.reset(scope: scope)
            #if os(macOS)
            macOSCacheKeyStore.wipe(scope: scope)
            #endif
            let dir: URL
            do {
                dir = try rawEncryptedMediaCacheDirectory(create: false)
            } catch {
                removed = false
                SecureLogger.error("Failed to resolve encrypted media cache directory during wipe: \(error)", category: .security)
                return
            }
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            var seenPaths = Set<String>()
            let purgeTargets = urls
                .flatMap { decodedCachePurgeTargets(for: $0, in: dir) }
                .filter { seenPaths.insert($0.path).inserted }
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                if !AppSupportFileStore.isMissingFileError(error) {
                    removed = !FileManager.default.fileExists(atPath: dir.path)
                    if !removed {
                        SecureLogger.error("Failed to delete encrypted remote media cache directory: \(error)", category: .security)
                    }
                }
            }
            purgeDecodedCaches(targets: purgeTargets)
        }
        return removed
    }

    /// Invalidates any in-flight downloads before clearing RAM and disk caches so a
    /// racing download started before Stealth backgrounding or history clear cannot
    /// re-populate disk or RAM caches after cleanup. Returns `true` only when the
    /// on-disk cache directory is confirmed absent.
    @discardableResult
    func invalidateAndClearEncryptedRemoteMediaCache() -> Bool {
        Self.clearEncryptedRemoteMediaCache()
    }

    /// Invalidates any in-flight download for `descriptor`'s plaintext hash
    /// (so a pending `/clear` or message deletion cannot write stale plaintext
    /// after removal) and deletes any file already cached on disk or in RAM.
    func invalidateEncryptedMediaCache(for descriptor: EncryptedRemoteMediaDescriptor) {
        Self.removeCachedDecryptedFile(for: descriptor)
    }

    /// Removes only `descriptor`'s extension-qualified disk file and decoded
    /// caches without invalidating shared RAM or in-flight state for another
    /// surviving descriptor that shares the same cache key.
    nonisolated static func removeCachedDecryptedFileOnly(for descriptor: EncryptedRemoteMediaDescriptor) {
        let scope = cacheScopeKey()
        guard let cacheKey = decryptedCacheKey(for: descriptor),
              let fileName = decryptedCacheFileName(for: descriptor) else { return }
        cacheState.performFileInvalidation(scope: scope, fileKey: fileName) {
            guard let dir = try? rawEncryptedMediaCacheDirectory(create: false) else { return }
            removeCandidateDecryptedFiles(for: descriptor, cacheKey: cacheKey, in: dir)
        }
    }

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
    nonisolated static func removeCachedDecryptedFile(for descriptor: EncryptedRemoteMediaDescriptor) {
        let scope = cacheScopeKey()
        guard let hashKey = decryptedCacheKey(for: descriptor) else { return }
        cacheState.performHashInvalidation(scope: scope, hashKey: hashKey) {
            clearEphemeralPlaintext(for: descriptor)
            guard let dir = try? rawEncryptedMediaCacheDirectory(create: false) else { return }
            removeCandidateDecryptedFiles(for: descriptor, cacheKey: hashKey, in: dir)
        }
    }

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

private final class SendableDefaultsRef: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}
