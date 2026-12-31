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
import Synchronization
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
    static let authExpirySeconds: TimeInterval = 5 * 60

    private struct HostCooldownKey: Hashable {
        // periphery:ignore - read only via the synthesized Hashable
        let host: String
        // periphery:ignore - read only via the synthesized Hashable
        let contentType: String
    }

    private final class VerifiedImageCache: Sendable {
        private struct ImageBox: @unchecked Sendable {
            let value: ImageDownsampler.PlatformImage
        }

        private struct State: @unchecked Sendable {
            var generation: UInt64 = 0
            let cache: NSCache<NSString, ImageDownsampler.PlatformImage> = {
                let c = NSCache<NSString, ImageDownsampler.PlatformImage>()
                c.countLimit = 32
                c.totalCostLimit = 24 * 1024 * 1024
                return c
            }()
        }

        private let state = Mutex(State())

        func lookup(_ key: String) -> (image: ImageDownsampler.PlatformImage?, generation: UInt64) {
            let result = state.withLock { state -> (ImageBox?, UInt64) in
                let box = state.cache.object(forKey: key as NSString).map(ImageBox.init(value:))
                return (box, state.generation)
            }
            return (result.0?.value, result.1)
        }

        func store(_ image: ImageDownsampler.PlatformImage, for key: String, cost: Int, expectedGeneration: UInt64) {
            let boxed = ImageBox(value: image)
            state.withLock { state in
                guard state.generation == expectedGeneration else { return }
                state.cache.setObject(boxed.value, forKey: key as NSString, cost: cost)
            }
        }

        func reset() {
            state.withLock { state in
                state.generation &+= 1
                state.cache.removeAllObjects()
            }
        }
    }

    final class LockedCacheState: Sendable {
        private struct ActiveDownload: Sendable {
            let scope: String
            let hashKey: String
            let fileKey: String?
            /// An outgoing send has no descriptor until its upload finishes, so
            /// no hash or file invalidation can match it, and its media is not
            /// in history yet, so a prune skips it. Only a wipe of its scope
            /// drops it.
            var isOutgoingSend = false
        }

        private struct State: Sendable {
            var nextToken: UInt64 = 1
            var activeDownloads: [UInt64: ActiveDownload] = [:]
        }

        private let state = Mutex(State())

        func beginDownload(scope: String, hashKey: String, fileKey: String?) -> UInt64 {
            begin(ActiveDownload(scope: scope, hashKey: hashKey, fileKey: fileKey))
        }

        func beginOutgoingSend(scope: String) -> UInt64 {
            begin(ActiveDownload(scope: scope, hashKey: "", fileKey: nil, isOutgoingSend: true))
        }

        private func begin(_ entry: ActiveDownload) -> UInt64 {
            state.withLock { state in
                let token = state.nextToken
                state.nextToken &+= 1
                if state.nextToken == 0 {
                    state.nextToken = 1
                }
                state.activeDownloads[token] = entry
                return token
            }
        }

        func endDownload(token: UInt64) {
            state.withLock { _ = $0.activeDownloads.removeValue(forKey: token) }
        }

        func isCurrent(token: UInt64) -> Bool {
            state.withLock { $0.activeDownloads[token] != nil }
        }

        func performWipe(scope: String, operation: () -> Void) {
            state.withLock { state in
                for (token, entry) in state.activeDownloads where entry.scope == scope {
                    state.activeDownloads.removeValue(forKey: token)
                }
                operation()
            }
        }

        func performHashInvalidation(scope: String, hashKey: String, operation: () -> Void) {
            state.withLock { state in
                for (token, entry) in state.activeDownloads where entry.scope == scope && entry.hashKey == hashKey {
                    state.activeDownloads.removeValue(forKey: token)
                }
                operation()
            }
        }

        func performFileInvalidation(scope: String, fileKey: String, operation: () -> Void) {
            state.withLock { state in
                for (token, entry) in state.activeDownloads where entry.scope == scope && entry.fileKey == fileKey {
                    state.activeDownloads.removeValue(forKey: token)
                }
                operation()
            }
        }

        func performPrune(
            scope: String,
            retainingCacheKeys: Set<String>,
            retainingFileNames: Set<String>?,
            operation: () -> Void
        ) {
            state.withLock { state in
                for (token, entry) in state.activeDownloads where entry.scope == scope && !entry.isOutgoingSend {
                    let isRetained: Bool
                    if let retainingFileNames {
                        isRetained = entry.fileKey.map { retainingFileNames.contains($0) } ?? false
                    } else {
                        isRetained = retainingCacheKeys.contains(entry.hashKey)
                    }
                    if !isRetained {
                        state.activeDownloads.removeValue(forKey: token)
                    }
                }
                operation()
            }
        }

        func performStoreIfCurrent<T: Sendable>(token: UInt64, operation: () -> T) -> T? {
            state.withLock { state in
                guard state.activeDownloads[token] != nil else {
                    return nil
                }
                return operation()
            }
        }
    }

    final class LockedLegacySweepState: Sendable {
        private let sweptScopes = Mutex<Set<String>>([])

        func hasSwept(scope: String) -> Bool {
            sweptScopes.withLock { $0.contains(scope) }
        }

        func markSwept(scope: String) {
            sweptScopes.withLock { _ = $0.insert(scope) }
        }

        func reset(scope: String) {
            sweptScopes.withLock { _ = $0.remove(scope) }
        }
    }

    nonisolated static let cacheState = LockedCacheState()
    nonisolated static let legacySweepState = LockedLegacySweepState()

    nonisolated static func cacheScopeKey() -> String {
        if TestEnvironment.isRunningTests, let override = BlossomMediaCacheTestScope.directoryOverride {
            return ImageDownsampler.canonicalFileURL(for: override).path
        }
        return ""
    }

    private let cache = VerifiedImageCache()
    var panicGeneration: UInt64 = 0
    private var failedHostCooldownUntil: [HostCooldownKey: Date] = [:]
    private var lastCooldownObservationAt: Date?
    let defaults: UserDefaults
    let dependencies: BlossomMediaDependencies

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

    func resolveUploadTarget(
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

    func performBlossomUpload(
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
        var retriedAfterSessionRebuild = false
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
                // `TorURLSession.rebuild()` (return to foreground, Tor restart)
                // cancels in-flight requests without cancelling this task. Wait
                // for Tor and send to the same server once more; the loop signs
                // a new auth event. A cancelled task or a panic wipe still stops here.
                guard !retriedAfterSessionRebuild,
                      panicGeneration == generation,
                      !Task.isCancelled else {
                    throw CancellationError()
                }
                retriedAfterSessionRebuild = true
                guard dependencies.isNetworkActivationAllowed() else {
                    throw BlossomMediaError.networkDisabled
                }
                // `awaitReady` also returns false when this task is cancelled
                // during the wait, so check cancellation before the Tor error.
                let torReady = await dependencies.awaitTorReady()
                guard panicGeneration == generation, !Task.isCancelled else {
                    throw CancellationError()
                }
                guard torReady else {
                    throw BlossomMediaError.torNotReady
                }
                remainingCandidates.insert(baseURL, at: 0)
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

    nonisolated static func decodeDownsampledCGImage(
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

}

final class SendableDefaultsRef: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}
