//
// BlossomMediaService+EncryptedCache.swift
// bitchat
//
// Encrypted remote media RAM/disk cache management, macOS ChaCha20-Poly1305
// at-rest cache sealing, eviction caps, and panic/invalidation cleanup.
//
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import BitLogger
#if os(macOS)
import AppKit
import BitNostrCore
import CryptoKit
#else
import UIKit
#endif
import Foundation
import Synchronization

extension BlossomMediaService {
    // MARK: - End-to-End Encrypted Remote Media (1:1 DMs & Groups)

    nonisolated static let maxEncryptedMediaBytes = EncryptedRemoteMedia.maxPlaintextBytes
    nonisolated static let maxEncryptedMediaCacheTotalBytes = 50 * 1024 * 1024

    /// Bounded RAM-only cache for decrypted media in Stealth Mode and
    /// `DisappearingTimer.ephemeral` (`duration == 0`) conversations so
    /// plaintext bytes never touch `Library/Caches/bitchat-encrypted-media/`.
    final class EphemeralDecryptedMediaCache: Sendable {
        private struct State: Sendable {
            var entries: [String: (data: Data, insertedAt: Date)] = [:]
            var totalBytes = 0
        }

        private let state = Mutex(State())
        private let maxEntries = 16
        private let maxTotalBytes = 16 * 1024 * 1024

        func lookup(_ key: String) -> Data? {
            state.withLock { $0.entries[key]?.data }
        }

        func store(_ data: Data, for key: String) {
            guard !data.isEmpty, data.count <= maxTotalBytes else { return }
            state.withLock { state in
                if let prior = state.entries.removeValue(forKey: key) {
                    state.totalBytes = max(0, state.totalBytes - prior.data.count)
                }
                while (!state.entries.isEmpty && state.entries.count >= maxEntries)
                        || (state.totalBytes + data.count > maxTotalBytes && !state.entries.isEmpty) {
                    guard let oldestKey = state.entries.min(by: { $0.value.insertedAt < $1.value.insertedAt })?.key,
                          let evicted = state.entries.removeValue(forKey: oldestKey) else {
                        break
                    }
                    state.totalBytes = max(0, state.totalBytes - evicted.data.count)
                }
                state.entries[key] = (data, Date())
                state.totalBytes += data.count
            }
        }

        func remove(_ key: String) {
            state.withLock { state in
                if let removed = state.entries.removeValue(forKey: key) {
                    state.totalBytes = max(0, state.totalBytes - removed.data.count)
                }
            }
        }

        func retainOnly(_ retainedKeys: Set<String>) {
            state.withLock { state in
                for key in Array(state.entries.keys) where !retainedKeys.contains(key) {
                    if let removed = state.entries.removeValue(forKey: key) {
                        state.totalBytes = max(0, state.totalBytes - removed.data.count)
                    }
                }
            }
        }

        func reset() {
            state.withLock { state in
                state.entries.removeAll()
                state.totalBytes = 0
            }
        }
    }

    nonisolated static let ephemeralPlaintextCache = EphemeralDecryptedMediaCache()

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
    private final class MacOSCacheKeyStore: Sendable {
        private let cachedKeysByScope = Mutex<[String: SymmetricKey]>([:])

        private static func keychainAccount(for scope: String) -> String {
            guard !scope.isEmpty else { return macOSCacheKeyName }
            return "\(macOSCacheKeyName).\(Data(scope.utf8).sha256Fingerprint().prefix(16))"
        }

        func resolveExistingKey(scope: String) -> SymmetricKey? {
            cachedKeysByScope.withLock { cachedKeysByScope in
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
        }

        func resolveOrCreateKey(scope: String) -> SymmetricKey? {
            cachedKeysByScope.withLock { cachedKeysByScope in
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
        }

        func wipe(scope: String) {
            cachedKeysByScope.withLock { cachedKeysByScope in
                cachedKeysByScope.removeValue(forKey: scope)
                let account = Self.keychainAccount(for: scope)
                _ = KeychainManager.makeDefault().deleteIdentityKey(forKey: account)
            }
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
    nonisolated static func purgeLegacyDecryptedCacheFilesIfNeeded() {
        guard let dir = try? rawEncryptedMediaCacheDirectory(create: false) else { return }
        purgeLegacyDecryptedCacheFilesIfNeeded(in: dir)
    }

    nonisolated private static func purgeLegacyDecryptedCacheFilesIfNeeded(in dir: URL) {
        let scope = cacheScopeKey()
        guard !legacySweepState.hasSwept(scope: scope) else { return }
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
        var removedAll = true
        for url in urls where !url.lastPathComponent.hasPrefix(decryptedCacheFilenamePrefix) {
            let purgeTargets = decodedCachePurgeTargets(for: url, in: dir)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                purgeDecodedCaches(targets: purgeTargets)
            } else {
                removedAll = false
            }
        }
        // Not marked after a failed delete, so a later cache access tries again.
        if removedAll {
            legacySweepState.markSwept(scope: scope)
        }
    }

    /// Returns the lowercased extension-qualified cache filename (`v2-<key>.<ext>`)
    /// matching `expectedDecryptedFileURL(for:createDirectory:false)?.lastPathComponent`.
    nonisolated static func decryptedCacheFileName(for descriptor: EncryptedRemoteMediaDescriptor) -> String? {
        guard let cacheKey = decryptedCacheKey(for: descriptor) else { return nil }
        return decryptedCacheFileName(for: descriptor, cacheKey: cacheKey)
    }

    nonisolated private static func decryptedCacheFileName(
        for descriptor: EncryptedRemoteMediaDescriptor,
        cacheKey: String
    ) -> String {
        "\(decryptedCacheFilenamePrefix)\(cacheKey).\(descriptor.safeFileExtension)".lowercased()
    }

    /// Cached media that only dropped messages used.
    struct OrphanedCachedMedia: Sendable {
        let descriptor: EncryptedRemoteMediaDescriptor
        /// A kept message uses the same key under another file extension, so
        /// only this extension's file may go.
        let sharesCacheKey: Bool

        func removeFromCache() {
            if sharesCacheKey {
                BlossomMediaService.removeCachedDecryptedFileOnly(for: descriptor)
            } else {
                BlossomMediaService.removeCachedDecryptedFile(for: descriptor)
            }
        }
    }

    /// The cache files that `dropped` messages use and `surviving` ones do not.
    nonisolated static func orphanedCachedMedia(
        dropped: [BitchatMessage],
        surviving: [BitchatMessage]
    ) -> [OrphanedCachedMedia] {
        guard !dropped.isEmpty else { return [] }
        func cacheEntry(_ message: BitchatMessage) -> (EncryptedRemoteMediaDescriptor, key: String, fileName: String)? {
            guard let descriptor = EncryptedRemoteMedia.parseMarker(from: message.content),
                  let key = decryptedCacheKey(for: descriptor) else { return nil }
            return (descriptor, key, decryptedCacheFileName(for: descriptor, cacheKey: key))
        }
        var survivingKeys = Set<String>()
        var seenFileNames = Set<String>()
        for entry in surviving.compactMap(cacheEntry) {
            survivingKeys.insert(entry.key)
            seenFileNames.insert(entry.fileName)
        }
        return dropped.compactMap(cacheEntry)
            .filter { seenFileNames.insert($0.fileName).inserted }
            .map { OrphanedCachedMedia(descriptor: $0.0, sharesCacheKey: survivingKeys.contains($0.key)) }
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
            var removedAllLegacy = true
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
                    _ = removeDecryptedFile(url, in: dir)
                } else {
                    if !removeDecryptedFile(url, in: dir) {
                        removedAllLegacy = false
                    }
                }
            }
            if removedAllLegacy {
                legacySweepState.markSwept(scope: scope)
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
        return try? SealedEnvelopeCodec.open(
            raw,
            using: key,
            magic: macOSCacheMagic,
            aad: macOSCacheAAD(for: url.lastPathComponent)
        )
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
        let token: UInt64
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
            let envelope = try SealedEnvelopeCodec.seal(
                plaintext,
                using: key,
                magic: macOSCacheMagic,
                aad: macOSCacheAAD(for: target.lastPathComponent)
            )
            try envelope.write(to: target, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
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

    nonisolated private static func removeDecryptedFile(_ url: URL, in dir: URL) -> Bool {
        let purgeTargets = decodedCachePurgeTargets(for: url, in: dir)
        guard (try? FileManager.default.removeItem(at: url)) != nil else {
            return false
        }
        purgeDecodedCaches(targets: purgeTargets)
        return true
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


    nonisolated static func removeCachedDecryptedFile(for descriptor: EncryptedRemoteMediaDescriptor) {
        let scope = cacheScopeKey()
        guard let hashKey = decryptedCacheKey(for: descriptor) else { return }
        cacheState.performHashInvalidation(scope: scope, hashKey: hashKey) {
            clearEphemeralPlaintext(for: descriptor)
            guard let dir = try? rawEncryptedMediaCacheDirectory(create: false) else { return }
            removeCandidateDecryptedFiles(for: descriptor, cacheKey: hashKey, in: dir)
        }
    }

}
