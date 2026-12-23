//
// NotificationServiceProcessor+Locking.swift
// bitchat / bitchatNotificationServiceExtension
//
// Cross-process flock + in-process locking and panic-generation fencing shared
// between the main app and the Notification Service Extension.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#endif
import Foundation

extension NotificationServiceProcessor {
    private final class ScopedLockRegistry: @unchecked Sendable {
        private let registryLock = NSLock()
        private var locks: [String: NSLock] = [:]

        func lock(forKey key: String) -> NSLock {
            registryLock.withLock {
                if let existing = locks[key] {
                    return existing
                }
                let created = NSLock()
                locks[key] = created
                return created
            }
        }
    }

    private static let sharedLockRegistry = ScopedLockRegistry()
    private static let isRunningTests: Bool = {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        return NSClassFromString("XCTestCase") != nil
            || env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || ProcessInfo.processInfo.processName.contains("swiftpm-testing-helper")
            || env["GITHUB_ACTIONS"] != nil
            || env["CI"] != nil
        #else
        return false
        #endif
    }()

    static func defaultLockFileURL(appGroupID: String) -> URL? {
        #if DEBUG
        if isRunningTests { return nil }
        #endif
        return FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(".pushExt.lock", isDirectory: false)
    }

    private static func canonicalLockPath(for url: URL) -> String {
        let standardized = url.standardized
        guard standardized.isFileURL else { return standardized.path }
        let fm = FileManager.default
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardized.path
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
                return resolved.standardized.path
            }
        }
        return standardized.resolvingSymlinksInPath().standardized.path
    }

    private static func lockKey(defaults: UserDefaults?, lockFileURL: URL?) -> String {
        if let lockFileURL {
            return "file:\(canonicalLockPath(for: lockFileURL))"
        }
        if let defaults {
            return "defaults:\(UInt(bitPattern: ObjectIdentifier(defaults)))"
        }
        return "default"
    }

    enum SharedStateLockResult<T> {
        case acquired(T)
        case lockFailed
    }

    /// Serializes shared App Group push state across both in-process threads
    /// and separate OS processes (`bitchat` vs `bitchatNotificationServiceExtension`).
    /// Fails closed (returns `.lockFailed`) when a configured `lockFileURL` cannot
    /// be opened or locked with `flock`.
    static func withSharedStateLock<T>(
        defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil,
        _ body: (Int32) throws -> T
    ) rethrows -> SharedStateLockResult<T> {
        try withSharedStateLockCore(defaults: defaults, lockFileURL: lockFileURL, maxWait: nil) { lockFD in
            guard let lockFD else {
                return .lockFailed
            }
            return .acquired(try body(lockFD))
        }
    }

    /// How long a caller that must not stall waits for another process to
    /// release the lock file before it goes ahead without it.
    static let boundedLockWait: TimeInterval = 0.25
    private static let lockRetryMicroseconds: useconds_t = 5_000

    /// Variant for work that must neither stall nor be skipped: panic-wipe
    /// cleanup (`clearAll`) and privacy-tightening preference writes. It still
    /// runs under the in-process `NSLock`, with a `nil` descriptor when the
    /// lock file cannot be opened or locked, or when another process holds it
    /// for longer than `maxWait`.
    ///
    /// A body that runs without the lock file must change its marker (the
    /// panic generation or a preference) before it removes data. The
    /// extension reads both again after its own writes and takes them back
    /// when either changed, so a holder that was stalled inside its commit
    /// cannot put removed data back.
    static func withSharedStateLockAllowingFailure<T>(
        defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil,
        maxWait: TimeInterval = boundedLockWait,
        _ body: (Int32?) throws -> T
    ) rethrows -> T {
        try withSharedStateLockCore(
            defaults: defaults,
            lockFileURL: lockFileURL,
            maxWait: maxWait,
            body
        )
    }

    private static func withSharedStateLockCore<T>(
        defaults: UserDefaults?,
        lockFileURL: URL?,
        maxWait: TimeInterval?,
        _ body: (Int32?) throws -> T
    ) rethrows -> T {
        let lock = sharedLockRegistry.lock(
            forKey: lockKey(defaults: defaults, lockFileURL: lockFileURL)
        )
        lock.lock()
        defer { lock.unlock() }

        guard let lockFileURL else {
            return try body(-1)
        }
        let fd = openSharedLockFile(at: lockFileURL)
        guard fd >= 0 else {
            return try body(nil)
        }
        guard lockFile(fd, maxWait: maxWait) else {
            close(fd)
            return try body(nil)
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try body(fd)
    }

    /// Takes the exclusive `flock`. With `maxWait == nil` it blocks until the
    /// holder releases. Otherwise it polls without blocking and gives up once
    /// `maxWait` has passed, so a stalled holder cannot hold the caller up.
    private static func lockFile(_ fd: Int32, maxWait: TimeInterval?) -> Bool {
        guard let maxWait else {
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR {
                    continue
                }
                return false
            }
            return true
        }
        let waitNanoseconds = UInt64(max(0, maxWait) * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ waitNanoseconds
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR {
                continue
            }
            guard code == EWOULDBLOCK, DispatchTime.now().uptimeNanoseconds < deadline else {
                return false
            }
            usleep(lockRetryMicroseconds)
        }
        return true
    }

    private static func openSharedLockFile(at url: URL) -> Int32 {
        let path = url.path
        var exclusiveFD = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        if exclusiveFD < 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            exclusiveFD = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        }
        if exclusiveFD >= 0 {
            #if os(iOS)
            // Keep the lock file accessible when the extension wakes while locked.
            _ = try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
            #endif
            return exclusiveFD
        }
        return open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    }

    private static func readLockFileGeneration(fd: Int32) -> UInt64 {
        guard fd >= 0 else { return 0 }
        var raw: UInt64 = 0
        let bytesRead = withUnsafeMutableBytes(of: &raw) { buf in
            pread(fd, buf.baseAddress, buf.count, 0)
        }
        guard bytesRead == MemoryLayout<UInt64>.size else { return 0 }
        return UInt64(littleEndian: raw)
    }

    private static func writeLockFileGeneration(_ generation: UInt64, fd: Int32) {
        guard fd >= 0 else { return }
        var le = generation.littleEndian
        _ = withUnsafeBytes(of: &le) { buf in
            pwrite(fd, buf.baseAddress, buf.count, 0)
        }
    }

    static func readPanicGenerationLocked(from sharedDefaults: UserDefaults?, lockFileFD: Int32) -> UInt64 {
        let defaultsGen = (sharedDefaults?.object(forKey: panicGenerationKey) as? NSNumber)?.uint64Value ?? 0
        let fileGen = readLockFileGeneration(fd: lockFileFD)
        return max(defaultsGen, fileGen)
    }

    @discardableResult
    static func advancePanicGenerationLocked(in sharedDefaults: UserDefaults?, lockFileFD: Int32) -> UInt64 {
        let current = readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFileFD)
        var next = current &+ 1
        if next == 0 { next = 1 }
        writeLockFileGeneration(next, fd: lockFileFD)
        sharedDefaults?.set(NSNumber(value: next), forKey: panicGenerationKey)
        return next
    }

    static func currentPanicGeneration(
        in sharedDefaults: UserDefaults?,
        lockFileURL: URL? = nil
    ) -> UInt64 {
        let result = withSharedStateLock(defaults: sharedDefaults, lockFileURL: lockFileURL) { lockFD in
            _ = sharedDefaults?.synchronize()
            return readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD)
        }
        switch result {
        case .acquired(let generation):
            return generation
        case .lockFailed:
            return 0
        }
    }

}
