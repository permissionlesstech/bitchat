import Foundation
import ImageIO
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Decodes images via ImageIO thumbnail downsampling after validating header
/// dimensions against `ImageUtils` bounds, preventing OOM crashes
/// from decompression bombs even if an unvalidated file exists on disk.
enum ImageDownsampler {
    static let blurredPreviewMaxPixelSize = 64
    static let contactThumbnailMaxPixelSize = 200
    static let inlineMaxPixelSize = 1_024
    static let fullScreenMaxPixelSize = 2_048

    private static let maxTrackedPathGenerations = 1_024

    /// Resolves symlinks on the URL when it exists, or on its deepest existing
    /// ancestor directory when the leaf (or parent) has already been unlinked,
    /// so post-unlink cache purges compute the same canonical key as live loads.
    ///
    /// Uses `.standardized` (lexical) rather than `.standardizedFileURL`, which
    /// on physical iOS strips `/private` only for paths that currently exist on
    /// disk and would otherwise diverge before vs. after unlink.
    nonisolated static func canonicalFileURL(for url: URL) -> URL {
        let standardized = url.standardized
        guard standardized.isFileURL else { return standardized }
        let fm = FileManager.default
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardized
        }
        var current = standardized
        var trailingComponents: [String] = []
        while current.path != "/" {
            let component = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailingComponents.append(component)
            current = parent
            if fm.fileExists(atPath: current.path) {
                var resolved = current.resolvingSymlinksInPath()
                let reversed = Array(trailingComponents.reversed())
                for (index, trailing) in reversed.enumerated() {
                    let isLast = index == reversed.count - 1
                    resolved.appendPathComponent(
                        trailing,
                        isDirectory: isLast ? standardized.hasDirectoryPath : true
                    )
                }
                return resolved.standardized
            }
        }
        return standardized.resolvingSymlinksInPath().standardized
    }

    #if os(iOS)
    typealias PlatformImage = UIImage
    #else
    typealias PlatformImage = NSImage
    #endif

    private struct FileIdentity: Equatable {
        let size: UInt64
        let modDateNanoseconds: Int64
    }

    private final class CacheEntry {
        let image: PlatformImage
        let standardizedPath: String
        let key: NSString
        let fileIdentity: FileIdentity
        let token: UInt64

        init(
            image: PlatformImage,
            standardizedPath: String,
            key: NSString,
            fileIdentity: FileIdentity,
            token: UInt64
        ) {
            self.image = image
            self.standardizedPath = standardizedPath
            self.key = key
            self.fileIdentity = fileIdentity
            self.token = token
        }
    }

    final class DownsampledCache: NSObject, NSCacheDelegate, @unchecked Sendable {
        private let lock = NSLock()
        // Dedicated inner lock for keysByPath/activeTokenByKey so NSCacheDelegate
        // callbacks invoked synchronously inside NSCache never re-enter `lock`.
        private let keysLock = NSLock()
        private var wipeGeneration: UInt64 = 0
        private var generationByPath: [String: UInt64] = [:]
        private var generationOrder: [String] = []
        private var nextEntryToken: UInt64 = 0
        private var keysByPath: [String: Set<NSString>] = [:]
        private var activeTokenByKey: [NSString: UInt64] = [:]
        private let storage: NSCache<NSString, CacheEntry>

        init(countLimit: Int = 48, totalCostLimit: Int = 32 * 1024 * 1024) {
            let cache = NSCache<NSString, CacheEntry>()
            cache.countLimit = countLimit
            cache.totalCostLimit = totalCostLimit
            self.storage = cache
            super.init()
            cache.delegate = self
        }

        deinit {
            // NSCache holds an unowned(unsafe) delegate reference; detach before
            // ivar teardown so -[NSCache dealloc] cannot invoke willEvictObject
            // while properties such as `keysLock` are being destroyed.
            storage.delegate = nil
        }

        var _test_trackedPathCount: Int {
            keysLock.lock()
            defer { keysLock.unlock() }
            return keysByPath.count
        }

        var _test_trackedKeyCount: Int {
            keysLock.lock()
            defer { keysLock.unlock() }
            return keysByPath.values.reduce(0) { $0 + $1.count }
        }

        func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
            guard let entry = obj as? CacheEntry else { return }
            keysLock.lock()
            defer { keysLock.unlock() }
            guard activeTokenByKey[entry.key] == entry.token else { return }
            activeTokenByKey.removeValue(forKey: entry.key)
            removeTrackedKeyLocked(entry.key, forPath: entry.standardizedPath)
        }

        private static func canonicalPath(for url: URL) -> String {
            ImageDownsampler.canonicalFileURL(for: url).path
        }

        func cachedImage(for url: URL, maxPixelSize: Int) -> PlatformImage? {
            guard maxPixelSize > 0 else { return nil }
            let standardizedPath = Self.canonicalPath(for: url)
            guard let identity = Self.fileIdentity(atPath: standardizedPath) else {
                purge(standardizedPath: standardizedPath)
                return nil
            }
            let key = Self.cacheKey(forPath: standardizedPath, maxPixelSize: maxPixelSize, identity: identity)
            return lookup(key, standardizedPath: standardizedPath, currentIdentity: identity).image
        }

        func cachedImage(for url: URL, maxPixelSizes: [Int]) -> (image: PlatformImage, maxPixelSize: Int)? {
            let validSizes = maxPixelSizes.filter { $0 > 0 }
            guard !validSizes.isEmpty else { return nil }
            let standardizedPath = Self.canonicalPath(for: url)
            guard let identity = Self.fileIdentity(atPath: standardizedPath) else {
                purge(standardizedPath: standardizedPath)
                return nil
            }
            lock.lock()
            defer { lock.unlock() }
            purgeStaleEntriesLocked(forPath: standardizedPath, matching: identity)
            for size in validSizes {
                let key = Self.cacheKey(forPath: standardizedPath, maxPixelSize: size, identity: identity)
                if let entry = storage.object(forKey: key), entry.fileIdentity == identity {
                    return (entry.image, size)
                }
            }
            return nil
        }

        func loadDownsampledImage(
            from url: URL,
            maxPixelSize: Int,
            onDecodedBeforeStore: (() -> Void)? = nil
        ) -> PlatformImage? {
            guard maxPixelSize > 0 else { return nil }
            let standardizedURL = ImageDownsampler.canonicalFileURL(for: url)
            let standardizedPath = standardizedURL.path
            guard let initialIdentity = Self.fileIdentity(atPath: standardizedPath) else {
                purge(standardizedPath: standardizedPath)
                return nil
            }
            let key = Self.cacheKey(forPath: standardizedPath, maxPixelSize: maxPixelSize, identity: initialIdentity)
            let initial = lookup(key, standardizedPath: standardizedPath, currentIdentity: initialIdentity)
            if let cached = initial.image {
                return cached
            }
            let generation = initial.generation
            let pathGeneration = initial.pathGeneration
            let sourceOptions: CFDictionary = [
                kCGImageSourceShouldCache: false
            ] as CFDictionary
            let source: CGImageSource?
            #if os(macOS)
            switch BlossomMediaService.encryptedCachePayload(at: standardizedURL) {
            case .decrypted(let decryptedData):
                source = CGImageSourceCreateWithData(decryptedData as CFData, sourceOptions)
            case .unreadable:
                return nil
            case .notEncryptedCache:
                source = CGImageSourceCreateWithURL(standardizedURL as CFURL, sourceOptions)
            }
            #else
            source = CGImageSourceCreateWithURL(standardizedURL as CFURL, sourceOptions)
            #endif
            guard let source else {
                return nil
            }
            guard ImageUtils.validateDimensions(of: source) == nil else {
                return nil
            }

            let thumbnailOptions: CFDictionary = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ] as CFDictionary

            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else {
                return nil
            }

            let image: PlatformImage
            #if os(iOS)
            image = UIImage(cgImage: cgImage)
            #else
            image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            #endif
            let cost = max(1, cgImage.width * cgImage.height * 4)

            onDecodedBeforeStore?()

            guard let currentIdentity = Self.fileIdentity(atPath: standardizedPath) else {
                purge(standardizedPath: standardizedPath)
                return nil
            }
            guard currentIdentity == initialIdentity else {
                purge(standardizedPath: standardizedPath)
                return image
            }

            store(
                image,
                for: key,
                standardizedPath: standardizedPath,
                fileIdentity: currentIdentity,
                cost: cost,
                expectedGeneration: generation,
                expectedPathGeneration: pathGeneration
            )
            return image
        }

        func purge(url: URL) {
            purge(standardizedPath: Self.canonicalPath(for: url))
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            wipeGeneration &+= 1
            generationByPath.removeAll(keepingCapacity: false)
            generationOrder.removeAll(keepingCapacity: false)
            keysLock.lock()
            keysByPath.removeAll(keepingCapacity: false)
            activeTokenByKey.removeAll(keepingCapacity: false)
            keysLock.unlock()
            storage.removeAllObjects()
        }

        private func lookup(
            _ key: NSString,
            standardizedPath: String,
            currentIdentity: FileIdentity
        ) -> (image: PlatformImage?, generation: UInt64, pathGeneration: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            purgeStaleEntriesLocked(forPath: standardizedPath, matching: currentIdentity)
            let pathGen = generationByPath[standardizedPath] ?? 0
            guard let entry = storage.object(forKey: key),
                  entry.fileIdentity == currentIdentity else {
                return (nil, wipeGeneration, pathGen)
            }
            return (entry.image, wipeGeneration, pathGen)
        }

        private func store(
            _ image: PlatformImage,
            for key: NSString,
            standardizedPath: String,
            fileIdentity: FileIdentity,
            cost: Int,
            expectedGeneration: UInt64,
            expectedPathGeneration: UInt64
        ) {
            lock.lock()
            defer { lock.unlock() }
            guard wipeGeneration == expectedGeneration,
                  (generationByPath[standardizedPath] ?? 0) == expectedPathGeneration else {
                return
            }
            purgeStaleEntriesLocked(forPath: standardizedPath, matching: fileIdentity)

            keysLock.lock()
            nextEntryToken &+= 1
            let token = nextEntryToken
            let entry = CacheEntry(
                image: image,
                standardizedPath: standardizedPath,
                key: key,
                fileIdentity: fileIdentity,
                token: token
            )
            keysByPath[standardizedPath, default: []].insert(key)
            activeTokenByKey[key] = token
            keysLock.unlock()

            storage.setObject(entry, forKey: key, cost: cost)
        }

        private func purge(standardizedPath: String) {
            lock.lock()
            defer { lock.unlock() }
            if generationByPath[standardizedPath] == nil {
                while generationByPath.count >= ImageDownsampler.maxTrackedPathGenerations,
                      !generationOrder.isEmpty {
                    let oldestPath = generationOrder.removeFirst()
                    generationByPath.removeValue(forKey: oldestPath)
                }
                generationOrder.append(standardizedPath)
            }
            generationByPath[standardizedPath, default: 0] &+= 1
            keysLock.lock()
            let keys = keysByPath.removeValue(forKey: standardizedPath)
            if let keys {
                for key in keys {
                    activeTokenByKey.removeValue(forKey: key)
                }
            }
            keysLock.unlock()

            if let keys {
                for key in keys {
                    storage.removeObject(forKey: key)
                }
            }
        }

        private func purgeStaleEntriesLocked(forPath path: String, matching currentIdentity: FileIdentity) {
            keysLock.lock()
            let existingKeys = keysByPath[path] ?? []
            keysLock.unlock()
            guard !existingKeys.isEmpty else { return }

            var staleKeys: [NSString] = []
            for existingKey in existingKeys {
                if let existingEntry = storage.object(forKey: existingKey) {
                    if existingEntry.fileIdentity != currentIdentity {
                        staleKeys.append(existingKey)
                    }
                } else {
                    staleKeys.append(existingKey)
                }
            }
            guard !staleKeys.isEmpty else { return }

            keysLock.lock()
            for staleKey in staleKeys {
                activeTokenByKey.removeValue(forKey: staleKey)
                removeTrackedKeyLocked(staleKey, forPath: path)
            }
            keysLock.unlock()

            for staleKey in staleKeys {
                storage.removeObject(forKey: staleKey)
            }
        }

        private func removeTrackedKeyLocked(_ key: NSString, forPath path: String) {
            guard var keys = keysByPath[path] else { return }
            keys.remove(key)
            keysByPath[path] = keys.isEmpty ? nil : keys
        }

        private static func cacheKey(forPath path: String, maxPixelSize: Int, identity: FileIdentity) -> NSString {
            "\(path)#\(maxPixelSize)#\(identity.size)#\(identity.modDateNanoseconds)" as NSString
        }

        private static func fileIdentity(atPath path: String) -> FileIdentity? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modDate = attributes[.modificationDate] as? Date else {
                return nil
            }
            return FileIdentity(size: size, modDateNanoseconds: nanoseconds(for: modDate))
        }

        private static func nanoseconds(for date: Date) -> Int64 {
            let scaled = (date.timeIntervalSince1970 * 1_000_000_000).rounded()
            guard scaled.isFinite else { return 0 }
            if scaled >= 9.0e18 { return Int64.max }
            if scaled <= -9.0e18 { return Int64.min }
            return Int64(scaled)
        }
    }

    static let shared = DownsampledCache()

    static func cachedImage(for url: URL, maxPixelSize: Int) -> PlatformImage? {
        shared.cachedImage(for: url, maxPixelSize: maxPixelSize)
    }

    static func cachedImage(for url: URL, maxPixelSizes: [Int]) -> (image: PlatformImage, maxPixelSize: Int)? {
        shared.cachedImage(for: url, maxPixelSizes: maxPixelSizes)
    }

    static func purge(url: URL) {
        shared.purge(url: url)
    }

    static func resetForPanic() {
        shared.reset()
    }

    static func loadDownsampledImage(from url: URL, maxPixelSize: Int) -> PlatformImage? {
        shared.loadDownsampledImage(from: url, maxPixelSize: maxPixelSize)
    }
}
