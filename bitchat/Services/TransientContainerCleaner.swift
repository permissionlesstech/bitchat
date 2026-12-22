import BitLogger
import Foundation

/// Removes files that the system and its frameworks keep in the app container,
/// outside the app's own stores.
enum TransientContainerCleaner {
    /// True when the process runs inside a private per-app container (always on
    /// iOS; on macOS only when App Sandbox is active). Prevents unsandboxed
    /// macOS development builds from deleting shared user directories under
    /// `~/Library` or `$TMPDIR`.
    static var hasPrivateAppContainer: Bool {
        #if os(iOS)
        return true
        #else
        return ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        #endif
    }

    /// Clears transient OS- and framework-managed files during panic wipe:
    /// `tmp/` (e.g. PushToTalk avatar JPEGs, picker/export copies),
    /// `Library/Caches/Attachments`, `Library/HTTPStorages/<bundleID>`,
    /// `Library/WebKit/WebsiteData`, `Library/Caches/WebKit`, and shared
    /// `URLCache`/cookie storage. Returns `false` if anything is left, which
    /// keeps the panic wipe pending.
    static func clearForPanic(
        temporaryDirectory: URL? = nil,
        libraryDirectory: URL? = nil,
        bundleID: String = BitchatApp.bundleID,
        hasPrivateContainer: Bool = hasPrivateAppContainer,
        fileManager: FileManager = .default
    ) -> Bool {
        if temporaryDirectory == nil && libraryDirectory == nil {
            URLCache.shared.removeAllCachedResponses()
            HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        }

        var allSucceeded = true
        let allowUnscopedTempCleanup = temporaryDirectory != nil || hasPrivateContainer
        let tempDir = temporaryDirectory ?? fileManager.temporaryDirectory
        // No existence check first: the system can remove these folders at any
        // time, and a missing folder is a clean one.
        if allowUnscopedTempCleanup {
            do {
                let items = try fileManager.contentsOfDirectory(
                    at: tempDir,
                    includingPropertiesForKeys: nil
                )
                for item in items {
                    do {
                        try fileManager.removeItem(at: item)
                    } catch where AppSupportFileStore.isMissingFileError(error) {
                        continue
                    } catch {
                        allSucceeded = false
                        SecureLogger.warning(
                            "Failed to remove temporary item during panic wipe (\(item.lastPathComponent)): \(error)",
                            category: .session
                        )
                    }
                }
            } catch {
                if !AppSupportFileStore.isMissingFileError(error) {
                    allSucceeded = false
                    SecureLogger.warning(
                        "Failed to list temporary directory during panic wipe: \(error)",
                        category: .session
                    )
                }
            }
        }

        let resolvedLibraryDir: URL?
        if let libraryDirectory {
            resolvedLibraryDir = libraryDirectory
        } else {
            resolvedLibraryDir = try? fileManager.url(
                for: .libraryDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
        }

        if let resolvedLibraryDir {
            var transientDirs = [
                resolvedLibraryDir.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true)
            ]
            if libraryDirectory != nil || hasPrivateContainer {
                transientDirs.append(contentsOf: [
                    resolvedLibraryDir.appendingPathComponent("Caches/Attachments", isDirectory: true),
                    resolvedLibraryDir.appendingPathComponent("WebKit/WebsiteData", isDirectory: true),
                    resolvedLibraryDir.appendingPathComponent("Caches/WebKit", isDirectory: true)
                ])
            }
            for dir in transientDirs {
                do {
                    try fileManager.removeItem(at: dir)
                } catch where AppSupportFileStore.isMissingFileError(error) {
                    continue
                } catch {
                    allSucceeded = false
                    SecureLogger.warning(
                        "Failed to remove transient container during panic wipe (\(dir.lastPathComponent)): \(error)",
                        category: .session
                    )
                }
            }
        }

        return allSucceeded
    }

    /// Removes orphaned regular files in `tmp/` older than `maxAge` (default 24h),
    /// such as leaked PushToTalk avatar JPEGs and picker/export copies, without
    /// touching recently created files or framework subdirectories.
    @discardableResult
    static func sweepStaleTemporaryFiles(
        in temporaryDirectory: URL? = nil,
        maxAge: TimeInterval = 24 * 3600,
        now: Date = Date(),
        hasPrivateContainer: Bool = hasPrivateAppContainer,
        fileManager: FileManager = .default
    ) -> Int {
        guard temporaryDirectory != nil || hasPrivateContainer else {
            return 0
        }
        let tempDir = temporaryDirectory ?? fileManager.temporaryDirectory
        guard let items = try? fileManager.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return 0
        }
        let cutoff = now.addingTimeInterval(-max(0, maxAge))
        var removedCount = 0
        for item in items {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }
            if (try? fileManager.removeItem(at: item)) != nil {
                removedCount += 1
            }
        }
        if removedCount > 0 {
            SecureLogger.info("🧹 Swept \(removedCount) stale temporary file(s) from tmp/", category: .session)
        }
        return removedCount
    }
}
