import BitLogger
import BitFoundation
import Foundation
import Synchronization

struct PanicRecoveryIntent {
    let fileMarkerEstablished: Bool
    let externalMarkerEstablished: Bool

    var hasDurableMarker: Bool {
        fileMarkerEstablished || externalMarkerEstablished
    }
}

/// Small, dependency-injectable transaction surface used by ChatViewModel.
/// Production persists the same intent in two independent locations before
/// any application state is erased. Tests can inject an ephemeral operation
/// set without touching the developer's Application Support directory.
struct PanicRecoveryOperations {
    let isPending: () throws -> Bool
    let begin: () -> PanicRecoveryIntent
    let wipeMedia: (PanicRecoveryIntent) throws -> Void
    let wipeTransientContainers: () -> Bool
    let complete: () throws -> Void

    init(
        isPending: @escaping () throws -> Bool,
        begin: @escaping () -> PanicRecoveryIntent,
        wipeMedia: @escaping (PanicRecoveryIntent) throws -> Void,
        wipeTransientContainers: @escaping () -> Bool = { true },
        complete: @escaping () throws -> Void
    ) {
        self.isPending = isPending
        self.begin = begin
        self.wipeMedia = wipeMedia
        self.wipeTransientContainers = wipeTransientContainers
        self.complete = complete
    }

    static func ephemeral(
        wipeMedia: @escaping () throws -> Void = {}
    ) -> PanicRecoveryOperations {
        PanicRecoveryOperations(
            isPending: { false },
            begin: {
                PanicRecoveryIntent(
                    fileMarkerEstablished: false,
                    externalMarkerEstablished: false
                )
            },
            wipeMedia: { _ in try wipeMedia() },
            complete: {}
        )
    }

    static func live(
        fileStore: BLEIncomingFileStore = .shared,
        defaults: UserDefaults = .standard
    ) -> PanicRecoveryOperations {
        let defaultsKey = "bitchat.panicResetPending"
        return PanicRecoveryOperations(
            isPending: {
                if defaults.bool(forKey: defaultsKey) {
                    return true
                }
                return try fileStore.isPanicRecoveryPending()
            },
            begin: {
                defaults.set(true, forKey: defaultsKey)
                let externalMarkerEstablished =
                    defaults.synchronize()
                    && defaults.bool(forKey: defaultsKey)

                let fileMarkerEstablished: Bool
                do {
                    try fileStore.markPanicRecoveryPending()
                    fileMarkerEstablished = true
                } catch {
                    fileMarkerEstablished = false
                    SecureLogger.error(
                        "Failed to persist file panic-recovery marker: \(error)",
                        category: .security
                    )
                }

                return PanicRecoveryIntent(
                    fileMarkerEstablished: fileMarkerEstablished,
                    externalMarkerEstablished: externalMarkerEstablished
                )
            },
            wipeMedia: { intent in
                try fileStore.panicWipe(
                    hasDurablePendingMarker: intent.hasDurableMarker
                )
            },
            wipeTransientContainers: {
                guard !TestEnvironment.isRunningTests else { return true }
                return ChatViewModel.clearTransientContainersForPanic()
            },
            complete: {
                // Keep the independent defaults latch until the file marker
                // has definitely cleared. Any failure therefore remains
                // visible to the next launch.
                try fileStore.completePanicRecovery()
                defaults.removeObject(forKey: defaultsKey)
                guard defaults.synchronize(),
                      !defaults.bool(forKey: defaultsKey) else {
                    throw BLEIncomingFileStore.PanicRecoveryError
                        .externalMarkerCommitFailed
                }
            }
        )
    }
}

/// Task-scoped store override so parallel tests exercising local media wipe or
/// receipt flush never touch `Application Support/files/`.
nonisolated enum LocalBLEMediaTestScope {
    @TaskLocal static var storeOverride: BLEIncomingFileStore?
}

struct BLEIncomingFileStore: @unchecked Sendable {
    /// Shared production store so `BLEService`, `PanicRecoveryOperations`,
    /// `ChatLiveVoiceCoordinator`, and startup maintenance operate on a single
    /// receipt cache and directory cache.
    static let shared = BLEIncomingFileStore()

    static var activeForLifecycle: BLEIncomingFileStore? {
        if TestEnvironment.isRunningTests {
            guard let override = LocalBLEMediaTestScope.storeOverride,
                  override.baseDirectory != nil else {
                return nil
            }
            return override
        }
        return .shared
    }

    enum PanicRecoveryError: Error {
        case externalMarkerCommitFailed
        case markerWriteFailed(Error)
        case markerWriteAndMediaWipeFailed(
            markerError: Error,
            mediaError: Error
        )
    }

    private final class StorageLock: @unchecked Sendable {
        let lock = NSLock()
        var wipeGeneration: UInt64 = 0
    }

    private final class PendingDeliveryTracker: Sendable {
        private let pendingDeliveryCounts = Mutex<[String: Int]>([:])

        func removeAll() {
            pendingDeliveryCounts.withLock { $0.removeAll(keepingCapacity: false) }
        }

        func beginPendingDelivery(path: String) {
            pendingDeliveryCounts.withLock { $0[path, default: 0] += 1 }
        }

        func finishPendingDelivery(path: String) {
            pendingDeliveryCounts.withLock { counts in
                if let count = counts[path] {
                    if count <= 1 {
                        counts.removeValue(forKey: path)
                    } else {
                        counts[path] = count - 1
                    }
                }
            }
        }

        func pendingDeliveryPathsSnapshot() -> Set<String> {
            pendingDeliveryCounts.withLock { Set($0.keys) }
        }
    }

    private static let defaultQuotaBytes: Int64 = 100 * 1024 * 1024
    /// How long managed media may stay on disk. Bounds by age what the quota
    /// only bounds by size; see `expireAgedMedia(retention:)`.
    static let defaultMediaRetention: TimeInterval = 7 * 24 * 60 * 60
    /// Kept outside `files/` so deleting the media tree cannot erase the
    /// fail-closed startup decision before the full panic has committed.
    private static let panicRecoveryPendingMarkerFileName = ".panic-recovery-pending"
    private static let legacyPanicRecoveryPendingMarkerFileName = ".panic-media-wipe-pending"
    private static let mediaSubdirectories = [
        "voicenotes/incoming",
        "voicenotes/outgoing",
        "images/incoming",
        "images/outgoing",
        "files/incoming",
        "files/outgoing"
    ]
    private static let incomingSubdirectories = [
        "voicenotes/incoming",
        "images/incoming",
        "files/incoming"
    ]
    private static let invalidFilenameCharacters =
        CharacterSet(charactersIn: "<>:\"|?*\0").union(.controlCharacters)
    private static let trailingTrimCharacters =
        CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
    /// Caps the sanitized basename so `<uuid>_<sanitized>` stays within a
    /// 117-byte constructed filename budget (80 sanitized + 37-byte UUID prefix).
    private static let maxSanitizedFileNameUTF8Bytes = 80
    /// Caps accepted path extensions so an oversized extension cannot starve
    /// the stem budget, truncate `defaultName`, or drop the MIME fallback.
    private static let maxAcceptedExtensionUTF8Bytes = 16
    /// APFS rejects filenames containing more than 31 consecutive non-zero
    /// canonical combining-class scalars in NFD form with `EILSEQ`.
    private static let maxConsecutiveCombiningMarks = 31
    /// Name prefix of in-flight live voice captures (progressively written by
    /// `ChatLiveVoiceCoordinator`). Quota eviction skips them by pattern —
    /// deleting one mid-stream unlinks the inode under an open `FileHandle`
    /// and kills playback — and the coordinator's startup sweep deletes any
    /// orphans a previous session left behind.
    static let liveCapturePrefix = "voice_live_"

    static var mediaProtectionAttributes: [FileAttributeKey: Any]? {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return nil
        #endif
    }

    static var mediaWriteOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        return options
    }

    static func createProtectedDirectory(
        at directory: URL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: mediaProtectionAttributes
        )
        AppSupportFileStore.excludeFromBackup(directory)
    }

    static func createMediaDirectoryTree(
        in baseDirectory: URL? = nil,
        subdirectory: String? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let root = try baseDirectory ?? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        try createProtectedDirectory(at: root, fileManager: fileManager)
        let filesDir = root.appendingPathComponent("files", isDirectory: true)
        try createProtectedDirectory(at: filesDir, fileManager: fileManager)
        guard let subdirectory, !subdirectory.isEmpty else {
            return filesDir
        }
        var current = filesDir
        for component in subdirectory.split(separator: "/") {
            current = current.appendingPathComponent(String(component), isDirectory: true)
            try createProtectedDirectory(at: current, fileManager: fileManager)
        }
        return current
    }

    static func applyMediaProtectionAndBackupExclusion(
        to url: URL,
        fileManager: FileManager = .default
    ) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        #if os(iOS)
        if let attributes = mediaProtectionAttributes {
            do {
                try fileManager.setAttributes(attributes, ofItemAtPath: url.path)
            } catch {
                SecureLogger.warning("⚠️ Failed to set media protection attributes: \(error)", category: .media)
            }
        }
        #endif
        AppSupportFileStore.excludeFromBackup(url)
    }

    /// Exposed so callers that write progressively into the store's
    /// directories (live voice captures) share the same file manager.
    let fileManager: FileManager
    private let baseDirectory: URL?
    private let dateProvider: () -> Date
    private let panicMarkerWriter: (Data, URL) throws -> Void
    private let quotaBytes: Int64
    private let storageLock: StorageLock
    private let privateMediaReceipts: BLEPrivateMediaReceiptStore
    private let pendingDeliveryTracker: PendingDeliveryTracker

    init(
        fileManager: FileManager = .default,
        baseDirectory: URL? = nil,
        dateProvider: @escaping () -> Date = Date.init,
        panicMarkerWriter: @escaping (Data, URL) throws -> Void = {
            try $0.write(to: $1, options: Self.mediaWriteOptions)
        },
        quotaBytes: Int64 = Self.defaultQuotaBytes,
        persistenceEnabledProvider: (@Sendable () -> Bool)? = nil
    ) {
        self.fileManager = fileManager
        self.baseDirectory = baseDirectory
        self.dateProvider = dateProvider
        self.panicMarkerWriter = panicMarkerWriter
        self.quotaBytes = max(0, quotaBytes)
        self.storageLock = StorageLock()
        self.privateMediaReceipts = BLEPrivateMediaReceiptStore(
            fileManager: fileManager,
            baseDirectory: baseDirectory,
            now: dateProvider,
            persistenceEnabledProvider: persistenceEnabledProvider
        )
        self.pendingDeliveryTracker = PendingDeliveryTracker()
    }

    /// Panic-wipe every managed incoming and outgoing media artifact before
    /// returning. Recreating the directory tree keeps later capture/receive
    /// paths usable without allowing a detached cleanup task to race them.
    func panicWipe(hasDurablePendingMarker: Bool = false) throws {
        try storageLock.lock.withLock {
            defer {
                storageLock.wipeGeneration &+= 1
                privateMediaReceipts.reset()
                pendingDeliveryTracker.removeAll()
            }

            let markerError: Error?
            do {
                try markPanicRecoveryPendingUnlocked()
                markerError = nil
            } catch {
                markerError = error
                SecureLogger.error(
                    "Could not persist file panic-recovery marker; attempting media deletion anyway: \(error)",
                    category: .security
                )
            }

            do {
                try resetFilesDirectoryUnlocked()
            } catch {
                if let markerError {
                    throw PanicRecoveryError.markerWriteAndMediaWipeFailed(
                        markerError: markerError,
                        mediaError: error
                    )
                }
                throw error
            }

            if let markerError, !hasDurablePendingMarker {
                throw PanicRecoveryError.markerWriteFailed(markerError)
            }
        }
    }

    /// Wipes every managed local media file and private-media receipt without
    /// writing panic recovery markers. Used when leaving disk persistence
    /// (Stealth / RAM-only transition) and on ephemeral app lifecycle bounds.
    func clearAllMedia() {
        let urlsToPurge: [URL] = storageLock.lock.withLock {
            defer {
                storageLock.wipeGeneration &+= 1
                privateMediaReceipts.reset()
                pendingDeliveryTracker.removeAll()
            }
            guard let filesDirectory = try? rootDirectory()
                .appendingPathComponent("files", isDirectory: true),
                  fileManager.fileExists(atPath: filesDirectory.path) else {
                return []
            }
            let collectedURLs = collectFileURLsUnlocked(in: filesDirectory)
            removeManagedFilesDirectoryUnlocked(at: filesDirectory)
            return collectedURLs
        }

        for url in urlsToPurge {
            ImageDownsampler.purge(url: url)
            WaveformCache.shared.purge(url: url)
        }
    }

    func flushPersistedReceiptsIfNeeded() {
        storageLock.lock.withLock {
            privateMediaReceipts.flushPersistedSnapshotIfNeeded()
        }
    }

    private func resetFilesDirectoryUnlocked() throws {
        let filesDirectory = try rootDirectory()
            .appendingPathComponent("files", isDirectory: true)
        if fileManager.fileExists(atPath: filesDirectory.path) {
            try fileManager.removeItem(at: filesDirectory)
        }
        try recreateEmptyMediaSubdirectoriesUnlocked()
    }

    private func recreateEmptyMediaSubdirectoriesUnlocked() throws {
        _ = try Self.createMediaDirectoryTree(
            in: baseDirectory,
            fileManager: fileManager
        )
        for subdirectory in Self.mediaSubdirectories {
            _ = try Self.createMediaDirectoryTree(
                in: baseDirectory,
                subdirectory: subdirectory,
                fileManager: fileManager
            )
        }
    }

    private func collectFileURLsUnlocked(in filesDirectory: URL) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: filesDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isRegularFile == true, values?.isSymbolicLink != true {
                urls.append(ImageDownsampler.canonicalFileURL(for: url))
            }
        }
        return urls
    }

    private func removeManagedFilesDirectoryUnlocked(at filesDirectory: URL) {
        do {
            try resetFilesDirectoryUnlocked()
        } catch {
            SecureLogger.warning(
                "⚠️ Failed to reset managed media directory cleanly; falling back to per-item wipe: \(error)",
                category: .media
            )
            if let enumerator = fileManager.enumerator(
                at: filesDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ) {
                let items = enumerator.compactMap { $0 as? URL }
                for item in items.reversed() {
                    try? fileManager.removeItem(at: item)
                }
            }
            try? recreateEmptyMediaSubdirectoriesUnlocked()
        }
    }

    func markPanicRecoveryPending() throws {
        try storageLock.lock.withLock {
            try markPanicRecoveryPendingUnlocked()
        }
    }

    private func markPanicRecoveryPendingUnlocked() throws {
        let markerURL = try panicRecoveryPendingMarkerURL()
        try Self.createProtectedDirectory(
            at: markerURL.deletingLastPathComponent(),
            fileManager: fileManager
        )
        try panicMarkerWriter(Data([1]), markerURL)
        AppSupportFileStore.excludeFromBackup(markerURL)
    }

    func isPanicRecoveryPending() throws -> Bool {
        try storageLock.lock.withLock {
            try panicRecoveryMarkerURLs().contains {
                fileManager.fileExists(atPath: $0.path)
            }
        }
    }

    func completePanicRecovery() throws {
        try storageLock.lock.withLock {
            for markerURL in try panicRecoveryMarkerURLs()
            where fileManager.fileExists(atPath: markerURL.path) {
                try fileManager.removeItem(at: markerURL)
            }
        }
    }

    /// Resolves (and creates) an incoming-media directory for callers that
    /// write progressively instead of via `save` (live voice captures).
    func incomingDirectory(subdirectory: String) throws -> URL {
        try Self.createMediaDirectoryTree(
            in: baseDirectory,
            subdirectory: subdirectory,
            fileManager: fileManager
        )
    }

    /// Writes an incoming payload to a globally unique `<uuid>_<sanitizedName>`
    /// file so distinct transfers, retries, and post-eviction arrivals never
    /// collide on a shared basename.
    func save(
        data: Data,
        preferredName: String?,
        subdirectory: String,
        fallbackExtension: String?,
        defaultPrefix: String
    ) -> URL? {
        storageLock.lock.withLock {
            do {
                let base = try Self.createMediaDirectoryTree(
                    in: baseDirectory,
                    subdirectory: subdirectory,
                    fileManager: fileManager
                )
                let sanitized = sanitizedFileName(
                    preferredName,
                    defaultName: "\(defaultPrefix)_\(Self.timestampString(from: dateProvider()))",
                    fallbackExtension: fallbackExtension
                )
                let destination = uniqueFileURL(in: base, sanitizedName: sanitized)
                try data.write(to: destination, options: Self.mediaWriteOptions)
                AppSupportFileStore.excludeFromBackup(destination)
                return destination
            } catch {
                SecureLogger.error("❌ Failed to persist incoming media: \(error)", category: .media)
                return nil
            }
        }
    }

    func resetPrivateMediaReceiptsForPanic() {
        storageLock.lock.withLock {
            privateMediaReceipts.reset()
            pendingDeliveryTracker.removeAll()
        }
    }

    /// Canonicalizes a file URL by resolving symlinks on the URL itself (if it
    /// exists) or its deepest existing ancestor (if not yet created or already
    /// unlinked), using lexical `.standardized` instead of `.standardizedFileURL`.
    ///
    /// On physical iOS devices `/var` is a symlink to `/private/var`, and
    /// `URL.standardizedFileURL` strips `/private` *only* when the path already
    /// exists on disk. Avoiding `.standardizedFileURL` ensures an existing
    /// directory and a not-yet-created or unlinked child file share the same prefix.
    nonisolated static func canonicalFileURL(
        for url: URL,
        fileManager: FileManager = .default
    ) -> URL {
        let standardized = url.standardized
        guard standardized.isFileURL else { return standardized }
        if fileManager.fileExists(atPath: standardized.path) {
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
            if fileManager.fileExists(atPath: current.path) {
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

    /// Marks an incoming file as awaiting asynchronous UI delivery so quota
    /// eviction and age-based retention cannot unlink it before the UI receives
    /// the message. Ref-counted per canonical path.
    func beginPendingDelivery(at url: URL) {
        pendingDeliveryTracker.beginPendingDelivery(
            path: Self.canonicalFileURL(for: url, fileManager: fileManager).path
        )
    }

    func finishPendingDelivery(at url: URL) {
        pendingDeliveryTracker.finishPendingDelivery(
            path: Self.canonicalFileURL(for: url, fileManager: fileManager).path
        )
    }

    var currentWipeGeneration: UInt64 {
        storageLock.lock.withLock { storageLock.wipeGeneration }
    }

    func privateMediaReceiptState(messageID: String) -> BLEPrivateMediaReceiptState {
        storageLock.lock.withLock {
            privateMediaReceipts.state(for: messageID)
        }
    }

    func commitPrivateMediaFile(
        messageID: String,
        storedURL: URL,
        expectedWipeGeneration: UInt64? = nil
    ) -> Bool {
        storageLock.lock.withLock {
            if let expectedWipeGeneration,
               storageLock.wipeGeneration != expectedWipeGeneration {
                return false
            }
            return privateMediaReceipts.commitAccepted(
                messageID: messageID,
                storedURL: storedURL
            )
        }
    }

    func commitPrivateMediaDeletion(
        messageIDs: [String],
        payloadRelativePaths: [String: String]
    ) -> Bool {
        storageLock.lock.withLock {
            privateMediaReceipts.recordDeleted(
                messageIDs: messageIDs,
                payloadRelativePaths: payloadRelativePaths
            )
        }
    }

    /// Explicit deletion of a legacy (non-stable-ID) incoming payload.
    /// Deletes only regular files directly inside an incoming media directory
    /// that are not owned by any stable receipt.
    @discardableResult
    func removeLegacyIncomingFile(relativePath: String) -> Bool {
        storageLock.lock.withLock {
            guard let payload = incomingPayloadURL(relativePath: relativePath),
                  privateMediaReceipts.isPayloadOwned(relativePath: relativePath) == false else {
                return false
            }
            guard fileManager.fileExists(atPath: payload.path),
                  (try? payload.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return false
            }
            do {
                try fileManager.removeItem(at: payload)
                return !fileManager.fileExists(atPath: payload.path)
            } catch {
                SecureLogger.warning(
                    "⚠️ Failed to remove explicitly deleted legacy media: \(error)",
                    category: .media
                )
                return false
            }
        }
    }

    /// Best-effort rollback for a payload whose durable receipt commit failed
    /// or whose raw delivery was rejected.
    func removeIncomingFile(at storedURL: URL) {
        storageLock.lock.withLock {
            guard isURLInsideFilesDirectory(storedURL) else { return }
            do {
                try fileManager.removeItem(at: storedURL)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            } catch {
                SecureLogger.warning(
                    "⚠️ Failed to roll back uncommitted incoming media: \(error)",
                    category: .media
                )
            }
        }
    }

    enum DirentEntry {
        case name(UnsafePointer<CChar>)
        case hidden
        case malformed
    }

    private static func direntFieldSize<Value>(_ _: KeyPath<dirent, Value>) -> Int {
        MemoryLayout<Value>.size
    }

    private static func direntFieldInt<T: BinaryInteger>(
        in entryRaw: UnsafeRawPointer,
        offset: Int,
        keyPath _: KeyPath<dirent, T>
    ) -> Int {
        Int(entryRaw.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    /// Reads `d_name` from a variable-length `readdir` record using interior
    /// pointer arithmetic so Swift never copies the fixed 1,024-byte `d_name`
    /// tuple past the end of `dd_buf`.
    static func parseDirentEntry(_ entryRaw: UnsafeRawPointer) -> DirentEntry {
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name),
              let reclenOffset = MemoryLayout<dirent>.offset(of: \.d_reclen),
              let namlenOffset = MemoryLayout<dirent>.offset(of: \.d_namlen) else {
            return .malformed
        }
        let maxNameBytes = direntFieldSize(\dirent.d_name)
        let reclen = direntFieldInt(in: entryRaw, offset: reclenOffset, keyPath: \.d_reclen)
        let namlen = direntFieldInt(in: entryRaw, offset: namlenOffset, keyPath: \.d_namlen)
        guard namlen > 0,
              namlen < maxNameBytes,
              reclen <= MemoryLayout<dirent>.size,
              reclen >= nameOffset + namlen + 1 else {
            return .malformed
        }
        let nameBytes = UnsafeRawBufferPointer(start: entryRaw + nameOffset, count: namlen + 1)
        guard nameBytes[namlen] == 0,
              !nameBytes.prefix(namlen).contains(0) else {
            return .malformed
        }
        // Skip ".", "..", and hidden files (matches `.skipsHiddenFiles`).
        if nameBytes[0] == 0x2E {
            return .hidden
        }
        return .name((entryRaw + nameOffset).bindMemory(to: CChar.self, capacity: namlen + 1))
    }

    /// Allocation-free POSIX directory scan that sums the live `st_size` of
    /// every non-hidden regular file across `incomingSubdirectories`. Avoids
    /// Foundation `URL` / `resourceValues` bridging overhead on the common
    /// under-cap path while remaining exact even under concurrent or in-place
    /// file writes (which do not update parent directory mtimes).
    static func incomingUsageBytesFast(base: URL) -> Int64? {
        var total: Int64 = 0
        for subdirectory in incomingSubdirectories {
            let dirPath = base.appendingPathComponent(subdirectory, isDirectory: true).path
            guard let dir = opendir(dirPath) else {
                if errno == ENOENT { continue }
                return nil
            }
            defer { closedir(dir) }
            let fd = dirfd(dir)
            guard fd >= 0 else { return nil }
            while true {
                errno = 0
                guard let entry = readdir(dir) else {
                    if errno != 0 { return nil }
                    break
                }
                let cstr: UnsafePointer<CChar>
                switch parseDirentEntry(UnsafeRawPointer(entry)) {
                case .name(let pointer):
                    cstr = pointer
                case .hidden:
                    continue
                case .malformed:
                    return nil
                }
                var st = stat()
                let rc = fstatat(fd, cstr, &st, AT_SYMLINK_NOFOLLOW)
                if rc != 0 {
                    if errno == ENOENT { continue }
                    return nil
                }
                if (st.st_mode & S_IFMT) == S_IFREG {
                    guard st.st_size >= 0 else { return nil }
                    let (nextTotal, overflow) = total.addingReportingOverflow(Int64(st.st_size))
                    if overflow { return nil }
                    total = nextTotal
                }
            }
        }
        return total
    }

    /// Frees least-recently-modified incoming files until `reservingBytes`
    /// fits under the quota. In-flight `voice_live_*` captures and files
    /// awaiting UI delivery are never evicted but still count toward usage.
    ///
    /// Public arrivals (`isPrivate == false`) can never evict committed private
    /// media received from contacts; private arrivals evict public files first
    /// before touching older private files.
    func enforceQuota(reservingBytes: Int, isPrivate: Bool = false) {
        storageLock.lock.withLock {
            do {
                let base = try filesDirectory()
                let reservedBytes = Int64(max(0, reservingBytes))
                let targetUsage = quotaBytes - reservedBytes
                // Fast path: check live byte usage without Foundation URL/attribute
                // allocations or receipt-ledger I/O when under quota. Skip when a
                // custom `FileManager` subclass is injected (e.g. test doubles).
                if type(of: fileManager) == FileManager.self,
                   let fastUsage = Self.incomingUsageBytesFast(base: base),
                   fastUsage <= targetUsage {
                    return
                }

                var rawFiles: [(url: URL, relativePath: String, size: Int64, modified: Date)] = []
                var currentUsage: Int64 = 0

                for subdirectory in Self.incomingSubdirectories {
                    let dir = base.appendingPathComponent(subdirectory, isDirectory: true)
                    guard fileManager.fileExists(atPath: dir.path),
                          let contents = try? fileManager.contentsOfDirectory(
                              at: dir,
                              includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                              options: [.skipsHiddenFiles]
                          ) else { continue }

                    for fileURL in contents {
                        guard let attrs = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                              attrs.isRegularFile == true,
                              let size = attrs.fileSize,
                              let modified = attrs.contentModificationDate else { continue }
                        let size64 = max(0, Int64(size))
                        let (nextUsage, usageOverflow) = currentUsage.addingReportingOverflow(size64)
                        currentUsage = usageOverflow ? Int64.max : nextUsage
                        let relativePath = "\(subdirectory)/\(fileURL.lastPathComponent)"
                        rawFiles.append((url: fileURL, relativePath: relativePath, size: size64, modified: modified))
                    }
                }

                // Fast path: when under quota, skip loading/scanning the receipt ledger completely.
                guard currentUsage > targetUsage else { return }

                // Single O(R) snapshot of owned private-media paths instead of O(F * R).
                // Fail closed (`ownedPaths == nil` => treat every file as private-owned)
                // so public arrivals can never evict committed private media if unreadable.
                let ownedPaths = privateMediaReceipts.ownedPayloadRelativePaths()
                let (diff, diffOverflow) = currentUsage.subtractingReportingOverflow(targetUsage)
                let needToFree = diffOverflow ? Int64.max : diff
                let protectedPaths = pendingDeliveryTracker.pendingDeliveryPathsSnapshot()

                var candidates: [(url: URL, size: Int64, modified: Date, isPrivateOwned: Bool)] = []
                candidates.reserveCapacity(rawFiles.count)
                for file in rawFiles {
                    let isPrivateOwned = ownedPaths?.contains(file.relativePath) ?? true
                    if isPrivate || !isPrivateOwned {
                        candidates.append((url: file.url, size: file.size, modified: file.modified, isPrivateOwned: isPrivateOwned))
                    }
                }
                candidates.sort { lhs, rhs in
                    if lhs.isPrivateOwned != rhs.isPrivateOwned {
                        return !lhs.isPrivateOwned
                    }
                    return lhs.modified < rhs.modified
                }
                var freedSpace: Int64 = 0
                for file in candidates {
                    guard freedSpace < needToFree else { break }
                    guard !file.url.lastPathComponent.hasPrefix(Self.liveCapturePrefix),
                          !protectedPaths.contains(Self.canonicalFileURL(for: file.url, fileManager: fileManager).path) else { continue }
                    do {
                        try fileManager.removeItem(at: file.url)
                        let (nextFreed, freedOverflow) = freedSpace.addingReportingOverflow(file.size)
                        freedSpace = freedOverflow ? Int64.max : nextFreed
                        SecureLogger.debug("🗑️ BCH-01-002: Deleted old incoming file to free space: \(file.url.lastPathComponent)", category: .security)
                    } catch {
                        SecureLogger.warning("⚠️ Failed to delete old file for quota: \(error)", category: .security)
                    }
                }

                if freedSpace > 0 {
                    SecureLogger.info("📊 BCH-01-002: Freed \(ByteCountFormatter.string(fromByteCount: freedSpace, countStyle: .file)) to stay within incoming files quota", category: .security)
                }
            } catch {
                SecureLogger.warning("⚠️ Could not enforce storage quota: \(error)", category: .security)
            }
        }
    }

    /// Deletes managed media older than `retention`, across both incoming and
    /// outgoing directories, skipping in-flight live captures.
    @discardableResult
    func expireAgedMedia(retention: TimeInterval = Self.defaultMediaRetention) -> Int {
        guard retention > 0 else { return 0 }

        return storageLock.lock.withLock {
            let cutoff = dateProvider().addingTimeInterval(-retention)
            let protectedPaths = pendingDeliveryTracker.pendingDeliveryPathsSnapshot()
            var removed = 0
            do {
                let base = try filesDirectory()
                for subdirectory in Self.mediaSubdirectories {
                    let dir = base.appendingPathComponent(subdirectory, isDirectory: true)
                    guard fileManager.fileExists(atPath: dir.path),
                          let contents = try? fileManager.contentsOfDirectory(
                              at: dir,
                              includingPropertiesForKeys: [.contentModificationDateKey],
                              options: [.skipsHiddenFiles]
                          ) else { continue }

                    for fileURL in contents {
                        guard let modified = try? fileURL.resourceValues(
                            forKeys: [.contentModificationDateKey]
                        ).contentModificationDate,
                              modified < cutoff,
                              !fileURL.lastPathComponent.hasPrefix(Self.liveCapturePrefix),
                              !protectedPaths.contains(Self.canonicalFileURL(for: fileURL, fileManager: fileManager).path) else {
                            continue
                        }

                        do {
                            try fileManager.removeItem(at: fileURL)
                            removed += 1
                        } catch {
                            SecureLogger.warning(
                                "⚠️ Failed to expire aged media file: \(error)",
                                category: .security
                            )
                        }
                    }
                }
            } catch {
                SecureLogger.warning("⚠️ Could not expire aged media: \(error)", category: .security)
                return removed
            }

            if removed > 0 {
                SecureLogger.info(
                    "🗑️ Expired \(removed) media file(s) older than the retention window",
                    category: .security
                )
            }
            return removed
        }
    }

    /// Removes all resident managed local BLE media and the private-media receipt ledger
    /// when switching to Stealth / RAM-only mode or leaving a RAM-only session, while
    /// skipping active `voice_live_*` captures and paths currently awaiting UI delivery.
    @discardableResult
    func purgeManagedMediaForPrivacyMode() -> Int {
        storageLock.lock.withLock {
            let protectedPaths = pendingDeliveryTracker.pendingDeliveryPathsSnapshot()
            var removed = 0
            if let base = try? filesDirectory() {
                for subdirectory in Self.mediaSubdirectories {
                    let dir = base.appendingPathComponent(subdirectory, isDirectory: true)
                    guard fileManager.fileExists(atPath: dir.path),
                          let contents = try? fileManager.contentsOfDirectory(
                              at: dir,
                              includingPropertiesForKeys: nil,
                              options: [.skipsHiddenFiles]
                          ) else { continue }
                    for fileURL in contents {
                        guard !fileURL.lastPathComponent.hasPrefix(Self.liveCapturePrefix),
                              !protectedPaths.contains(Self.canonicalFileURL(for: fileURL, fileManager: fileManager).path) else {
                            continue
                        }
                        if (try? fileManager.removeItem(at: fileURL)) != nil {
                            removed += 1
                        }
                    }
                }
            }
            privateMediaReceipts.reset()
            return removed
        }
    }

    /// Stamps media directories and resident payloads with the explicit
    /// protection class, leaving stronger classes untouched.
    @discardableResult
    func migrateFileProtectionIfNeeded() -> Int {
        storageLock.lock.withLock {
            if baseDirectory == nil {
                AppSupportFileStore.excludeApplicationSupportRootFromBackup()
            }
            if let filesDir = try? filesDirectory() {
                AppSupportFileStore.excludeFromBackup(filesDir)
            }
            #if os(iOS)
            guard let attributes = Self.mediaProtectionAttributes else { return 0 }
            var stamped = 0
            guard let base = try? filesDirectory() else { return 0 }
            for subdirectory in Self.mediaSubdirectories {
                let dir = base.appendingPathComponent(subdirectory, isDirectory: true)
                guard fileManager.fileExists(atPath: dir.path) else { continue }
                let files = (try? fileManager.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileProtectionKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                stamped += stampProtectionIfWeaker(dir, requireRegularFile: false, attributes: attributes)
                for fileURL in files {
                    guard !fileURL.lastPathComponent.hasPrefix(Self.liveCapturePrefix) else { continue }
                    stamped += stampProtectionIfWeaker(fileURL, requireRegularFile: true, attributes: attributes)
                }
            }
            return stamped
            #else
            return 0
            #endif
        }
    }

    #if os(iOS)
    private func stampProtectionIfWeaker(
        _ itemURL: URL,
        requireRegularFile: Bool,
        attributes: [FileAttributeKey: Any]
    ) -> Int {
        let values = try? itemURL.resourceValues(
            forKeys: [.isRegularFileKey, .isDirectoryKey, .fileProtectionKey]
        )
        if requireRegularFile {
            guard values?.isRegularFile == true else { return 0 }
        } else {
            guard values?.isDirectory == true else { return 0 }
        }
        if let current = values?.fileProtection,
           current != .none,
           current != .completeUntilFirstUserAuthentication {
            return 0
        }
        do {
            try fileManager.setAttributes(attributes, ofItemAtPath: itemURL.path)
            return 1
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return 0
        } catch {
            SecureLogger.warning("⚠️ Failed to migrate media file protection: \(error)", category: .security)
            return 0
        }
    }
    #endif

    // MARK: - Helpers

    private func incomingPayloadURL(relativePath: String) -> URL? {
        guard !relativePath.isEmpty,
              let base = try? filesDirectory().standardized else {
            return nil
        }
        let candidate = base
            .appendingPathComponent(relativePath, isDirectory: false)
            .standardized
        let parentPath = Self.canonicalFileURL(
            for: candidate.deletingLastPathComponent(),
            fileManager: fileManager
        ).path
        guard Self.incomingSubdirectories.contains(where: { relativeDirectory in
            Self.canonicalFileURL(
                for: base.appendingPathComponent(relativeDirectory, isDirectory: true),
                fileManager: fileManager
            ).path == parentPath
        }) else {
            return nil
        }
        return candidate
    }

    private func filesDirectory() throws -> URL {
        try Self.createMediaDirectoryTree(
            in: baseDirectory,
            fileManager: fileManager
        )
    }

    private func rootDirectory() throws -> URL {
        try baseDirectory ?? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
    }

    private func panicRecoveryPendingMarkerURL() throws -> URL {
        try rootDirectory().appendingPathComponent(Self.panicRecoveryPendingMarkerFileName, isDirectory: false)
    }

    private func panicRecoveryMarkerURLs() throws -> [URL] {
        let root = try rootDirectory()
        return [
            root.appendingPathComponent(Self.panicRecoveryPendingMarkerFileName, isDirectory: false),
            root.appendingPathComponent(Self.legacyPanicRecoveryPendingMarkerFileName, isDirectory: false)
        ]
    }

    private func isURLInsideFilesDirectory(_ url: URL) -> Bool {
        guard let filesDirectory = try? filesDirectory() else {
            return false
        }
        let canonicalFilesPath = Self.canonicalFileURL(
            for: filesDirectory,
            fileManager: fileManager
        ).path
        return Self.canonicalFileURL(
            for: url,
            fileManager: fileManager
        ).path.hasPrefix(canonicalFilesPath + "/")
    }

    private func sanitizedFileName(_ name: String?, defaultName: String, fallbackExtension: String?) -> String {
        var candidate = (name ?? "")
            .replacingOccurrences(of: "\0", with: "")
            .precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .components(separatedBy: Self.invalidFilenameCharacters)
            .joined(separator: "_")
            .trimmed
        if candidate.isEmpty { candidate = defaultName }
        if candidate.hasPrefix(".") { candidate = "_" + candidate }

        // Trim trailing dots before reading the extension so "photo.jpg." keeps
        // ".jpg" instead of becoming "photo.jpg.jpg".
        let trimmedCandidate = Self.trimTrailingWhitespaceAndDots(candidate)
        if !trimmedCandidate.isEmpty {
            candidate = trimmedCandidate
        }

        let maxUTF8Bytes = Self.maxSanitizedFileNameUTF8Bytes
        let maxExtUTF8Bytes = Self.maxAcceptedExtensionUTF8Bytes
        let rawExt = (candidate as NSString).pathExtension
        let rawStem = (candidate as NSString).deletingPathExtension

        let selectedExt: String?
        let sourceStem: String
        if !rawExt.isEmpty, rawExt.utf8.count <= maxExtUTF8Bytes {
            selectedExt = rawExt
            sourceStem = rawStem
        } else {
            selectedExt = fallbackExtension.flatMap { !$0.isEmpty && $0.utf8.count <= maxExtUTF8Bytes ? $0 : nil }
            sourceStem = rawExt.isEmpty ? candidate : rawStem
        }

        let baseBudget = selectedExt.map { maxUTF8Bytes - ($0.utf8.count + 1) } ?? maxUTF8Bytes
        let stem = Self.trimTrailingWhitespaceAndDots(
            sourceStem.truncatedToUTF8Bytes(baseBudget)
        )
        if !stem.isEmpty, !Self.exceedsAPFSCombiningMarkLimit(stem) {
            return selectedExt.map { "\(stem).\($0)" } ?? stem
        }

        return selectedExt.map { "\(defaultName).\($0)" } ?? defaultName
    }

    private static func exceedsAPFSCombiningMarkLimit(_ value: String) -> Bool {
        var consecutiveMarks = 0
        for scalar in value.decomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.canonicalCombiningClass == .notReordered {
                consecutiveMarks = 0
            } else {
                consecutiveMarks += 1
                if consecutiveMarks > maxConsecutiveCombiningMarks {
                    return true
                }
            }
        }
        return false
    }

    private static func trimTrailingWhitespaceAndDots(_ value: String) -> String {
        var result = value
        while let last = result.last,
              last.unicodeScalars.allSatisfy({ trailingTrimCharacters.contains($0) }) {
            result.removeLast()
        }
        return result
    }

    private func uniqueFileURL(in directory: URL, sanitizedName: String) -> URL {
        let directoryPath = Self.canonicalFileURL(for: directory, fileManager: fileManager).path
        let uniqueName = "\(UUID().uuidString)_\(sanitizedName)"
        let candidate = directory.appendingPathComponent(uniqueName, isDirectory: false)
        let candidatePath = Self.canonicalFileURL(for: candidate, fileManager: fileManager).path
        guard candidatePath.hasPrefix(directoryPath + "/") else {
            SecureLogger.warning("⚠️ Path traversal blocked: \(sanitizedName)", category: .security)
            return directory.appendingPathComponent("blocked_\(UUID().uuidString)", isDirectory: false)
        }
        return candidate.standardized
    }

    private static func timestampString(from date: Date) -> String {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        return String(
            format: "%04d%02d%02d_%02d%02d%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
    }
}
