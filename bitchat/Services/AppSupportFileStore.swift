//
// AppSupportFileStore.swift
// bitchat
//
// Shared Application Support JSON/binary file persistence helper with
// explicit per-store iOS FileProtectionType.
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import os

enum AppSupportFileProtection {
    case untilFirstUserAuthentication

    var writingOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        switch self {
        case .untilFirstUserAuthentication:
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        }
        #endif
        return options
    }

    #if os(iOS)
    var fileProtectionType: FileProtectionType {
        switch self {
        case .untilFirstUserAuthentication:
            return .completeUntilFirstUserAuthentication
        }
    }
    #endif
}

struct AppSupportFileStore {
    private static let ioQueue = DispatchQueue(
        label: "chat.bitchat.appSupportFileStore.io",
        qos: .utility
    )
    /// Dedicated serial queue for multi-MB encrypted private history snapshots
    /// so heavy history serialization never stalls small group/route writes.
    private static let historyIOQueue = DispatchQueue(
        label: "chat.bitchat.appSupportFileStore.historyIO",
        qos: .utility
    )
    private static let createdDirectories = OSAllocatedUnfairLock(initialState: Set<URL>())

    let fileURL: URL?
    let protection: AppSupportFileProtection
    private let queue: DispatchQueue

    init(
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        subdirectory: String,
        fileName: String,
        protection: AppSupportFileProtection,
        useDedicatedHistoryQueue: Bool = false
    ) {
        self.fileURL = persistsToDisk
            ? (fileURL ?? Self.defaultURL(subdirectory: subdirectory, fileName: fileName))
            : nil
        self.protection = protection
        self.queue = useDedicatedHistoryQueue ? Self.historyIOQueue : Self.ioQueue
    }

    static func defaultURL(subdirectory: String, fileName: String) -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) else { return nil }
        return base
            .appendingPathComponent(subdirectory, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// Waits for any in-flight background writes enqueued from the main thread.
    static func drainPendingWrites() {
        ioQueue.sync {}
        historyIOQueue.sync {}
    }

    /// Waits only for writes on this store's own serial I/O queue.
    func drainPendingWrites() {
        queue.sync {}
    }

    /// Runs arbitrary encode/seal/write work on the shared serial background I/O
    /// queue when called on the main thread, or inline when already off-main.
    static func performOffMain(_ work: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            ioQueue.async(execute: work)
        } else {
            work()
        }
    }

    /// Runs arbitrary encode/seal/write work on this store's serial I/O queue
    /// when called on the main thread, or inline when already off-main.
    func performOffMain(_ work: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            queue.async(execute: work)
        } else {
            work()
        }
    }

    /// Marks a file or directory as excluded from iCloud and local device backups.
    static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }

    /// Marks the app's Application Support root directory as excluded from
    /// iCloud and local device backups so media, group state, Tor state, and
    /// sealed stores never leave the device in a cloud backup.
    static func excludeApplicationSupportRootFromBackup() {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return }
        excludeFromBackup(base)
    }

    func writeRaw(
        _ data: Data,
        write: (Data, URL, Data.WritingOptions) throws -> Void = { try $0.write(to: $1, options: $2) }
    ) throws {
        guard let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        let needsCreate = Self.createdDirectories.withLock { !$0.contains(directory) }
        if needsCreate {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            Self.excludeFromBackup(directory)
            Self.createdDirectories.withLock { _ = $0.insert(directory) }
        }
        do {
            try write(data, fileURL, protection.writingOptions)
            Self.excludeFromBackup(fileURL)
        } catch {
            // Only retry when directory creation was skipped via cache and the directory
            // was actually removed externally; rethrow genuine write failures immediately.
            guard !needsCreate, !FileManager.default.fileExists(atPath: directory.path) else {
                throw error
            }
            Self.createdDirectories.withLock { _ = $0.remove(directory) }
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            Self.excludeFromBackup(directory)
            Self.createdDirectories.withLock { _ = $0.insert(directory) }
            try write(data, fileURL, protection.writingOptions)
            Self.excludeFromBackup(fileURL)
        }
    }

    func saveJSON<T: Encodable>(_ value: T, isEmpty: Bool = false) throws {
        guard let fileURL else { return }
        let encoded: Data? = isEmpty ? nil : try JSONEncoder().encode(value)
        if Thread.isMainThread {
            let store = self
            queue.async {
                if let encoded {
                    do {
                        try store.writeRaw(encoded)
                    } catch {
                        SecureLogger.error("Background JSON save failed: \(error)", category: .session)
                    }
                } else {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
            return
        }
        if let encoded {
            try writeRaw(encoded)
        } else {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func loadJSON<T: Decodable>(
        _ type: T.Type,
        readData: (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) throws -> T? {
        drainPendingWrites()
        guard let fileURL else {
            return nil
        }
        let data: Data
        do {
            data = try readData(fileURL)
        } catch {
            if Self.isMissingFileError(error) {
                return nil
            }
            throw error
        }
        return try JSONDecoder().decode(type, from: data)
    }

    /// Reads raw bytes on the background I/O queue, returning `nil` only when
    /// the file is confirmed absent (`ENOENT` / `NSFileReadNoSuchFileError`).
    func readRawAsync(completion: @escaping @Sendable (Result<Data?, Error>) -> Void) {
        guard let fileURL else {
            completion(.success(nil))
            return
        }
        queue.async {
            do {
                let data = try Data(contentsOf: fileURL)
                completion(.success(data))
            } catch {
                if Self.isMissingFileError(error) {
                    completion(.success(nil))
                } else {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Removes the file off the main thread when called on main; use
    /// `removeIgnoringErrors()` for synchronous panic-wipe deletion.
    func removeOffMain(shouldExecute: (@Sendable () -> Bool)? = nil) {
        guard let fileURL else { return }
        if Thread.isMainThread {
            queue.async {
                if let shouldExecute, !shouldExecute() {
                    return
                }
                try? FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        if let shouldExecute, !shouldExecute() {
            return
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    func removeIgnoringErrors() {
        drainPendingWrites()
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    func migrateProtectionIfNeeded(logContext: String) {
        #if os(iOS)
        guard let fileURL else { return }
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: protection.fileProtectionType],
                ofItemAtPath: fileURL.path
            )
        } catch {
            SecureLogger.warning("Failed to migrate \(logContext) file protection: \(error)", category: .session)
        }
        #endif
    }

    static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingFileError(underlying)
        }
        return false
    }

    // MARK: - ChaChaPoly Sealed JSON Persistence

    enum SealedReadOutcome<Value: Sendable>: Sendable {
        case loaded(Value, key: SymmetricKey)
        case empty
        case corrupt(Error?)
        case unavailable(Error?)
    }

    static func openSealedJSON<T: Decodable>(
        _ type: T.Type,
        from sealedData: Data,
        using key: SymmetricKey,
        wipePlaintext: Bool = false
    ) throws -> T {
        let box = try ChaChaPoly.SealedBox(combined: sealedData)
        var plaintext = try ChaChaPoly.open(box, using: key)
        defer {
            if wipePlaintext {
                KeychainSymmetricKey.wipe(&plaintext)
            }
        }
        return try JSONDecoder().decode(type, from: plaintext)
    }

    static func sealJSON<T: Encodable>(
        _ value: T,
        using key: SymmetricKey,
        wipePlaintext: Bool = false
    ) throws -> Data {
        var plaintext = try JSONEncoder().encode(value)
        defer {
            if wipePlaintext {
                KeychainSymmetricKey.wipe(&plaintext)
            }
        }
        return try ChaChaPoly.seal(plaintext, using: key).combined
    }

    func readSealedJSON<T: Decodable & Sendable>(
        _ type: T.Type,
        keychain: KeychainManagerProtocol,
        keyName: String,
        wipePlaintext: Bool = false,
        readData: ((URL) throws -> Data)? = nil
    ) -> SealedReadOutcome<T> {
        Self.drainPendingWrites()
        guard let fileURL else {
            return .empty
        }
        let readResult: Result<Data?, Error>
        do {
            let bytes = try (readData?(fileURL) ?? Data(contentsOf: fileURL))
            readResult = .success(bytes)
        } catch where Self.isMissingFileError(error) {
            readResult = .success(nil)
        } catch {
            readResult = .failure(error)
        }
        return Self.decodeSealedResult(
            type,
            readResult: readResult,
            keychain: keychain,
            keyName: keyName,
            wipePlaintext: wipePlaintext
        )
    }

    func readSealedJSONAsync<T: Decodable & Sendable>(
        _ type: T.Type,
        keychain: KeychainManagerProtocol,
        keyName: String,
        wipePlaintext: Bool = false,
        completion: @escaping @Sendable (SealedReadOutcome<T>) -> Void
    ) {
        readRawAsync { result in
            let outcome = Self.decodeSealedResult(
                type,
                readResult: result,
                keychain: keychain,
                keyName: keyName,
                wipePlaintext: wipePlaintext
            )
            completion(outcome)
        }
    }

    private static func decodeSealedResult<T: Decodable & Sendable>(
        _ type: T.Type,
        readResult: Result<Data?, Error>,
        keychain: KeychainManagerProtocol,
        keyName: String,
        wipePlaintext: Bool
    ) -> SealedReadOutcome<T> {
        switch readResult {
        case .success(nil):
            return .empty
        case .success(let sealedData?):
            switch KeychainSymmetricKey.read(from: keychain, forKey: keyName) {
            case .available(let key):
                do {
                    let decoded = try openSealedJSON(
                        type,
                        from: sealedData,
                        using: key,
                        wipePlaintext: wipePlaintext
                    )
                    return .loaded(decoded, key: key)
                } catch {
                    return .corrupt(error)
                }
            case .missing, .invalidLength:
                return .corrupt(nil)
            case .unavailable:
                return .unavailable(nil)
            }
        case .failure(let error):
            return isMissingFileError(error) ? .empty : .unavailable(error)
        }
    }
}
