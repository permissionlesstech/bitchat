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
import os.log
import Security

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
    private static let createdDirectories = OSAllocatedUnfairLock(initialState: Set<URL>())

    let fileURL: URL?
    let protection: AppSupportFileProtection

    init(
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        subdirectory: String,
        fileName: String,
        protection: AppSupportFileProtection
    ) {
        self.fileURL = persistsToDisk
            ? (fileURL ?? Self.defaultURL(subdirectory: subdirectory, fileName: fileName))
            : nil
        self.protection = protection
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
            Self.ioQueue.async {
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
        Self.drainPendingWrites()
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let data = try readData(fileURL)
        return try JSONDecoder().decode(type, from: data)
    }

    /// Reads and decodes JSON on the background I/O queue so cold-launch
    /// restores never perform synchronous file I/O on the main thread.
    func loadJSONAsync<T: Decodable>(
        _ type: T.Type,
        completion: @escaping (Result<T?, Error>) -> Void
    ) {
        guard let fileURL else {
            completion(.success(nil))
            return
        }
        Self.ioQueue.async {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                completion(.success(nil))
                return
            }
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try JSONDecoder().decode(T.self, from: data)
                completion(.success(decoded))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Reads raw bytes on the background I/O queue, returning `nil` when the
    /// file does not exist.
    func readRawAsync(completion: @escaping (Result<Data?, Error>) -> Void) {
        guard let fileURL else {
            completion(.success(nil))
            return
        }
        Self.ioQueue.async {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                completion(.success(nil))
                return
            }
            do {
                let data = try Data(contentsOf: fileURL)
                completion(.success(data))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Removes the file off the main thread when called on main; use
    /// `removeIgnoringErrors()` for synchronous panic-wipe deletion.
    func removeOffMain(shouldExecute: (@Sendable () -> Bool)? = nil) {
        guard let fileURL else { return }
        if Thread.isMainThread {
            Self.ioQueue.async {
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
        Self.drainPendingWrites()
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
}

/// Shared `@MainActor` controller for ChaChaPoly-sealed JSON files stored in
/// Application Support with a 256-bit Keychain symmetric key.
///
/// Centralizes cold-launch async restoration, locked-Keychain fail-closed
/// deferrals, latest-wins off-main write coalescing, and generation-gated
/// panic wipes so individual domain stores do not re-implement persistence
/// state machines.
@MainActor
final class SealedAppSupportStore<Payload: Codable & Sendable> {
    private final class GenerationGate: @unchecked Sendable {
        private struct State {
            var lifecycle: UInt64 = 0
            var write: UInt64 = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func currentLifecycle() -> UInt64 {
            state.withLock { $0.lifecycle }
        }

        func matchesLifecycle(_ expected: UInt64) -> Bool {
            state.withLock { $0.lifecycle == expected }
        }

        func bumpLifecycle() {
            state.withLock {
                $0.lifecycle &+= 1
                $0.write &+= 1
            }
        }

        func bumpWrite() -> (lifecycle: UInt64, write: UInt64) {
            state.withLock {
                $0.write &+= 1
                return ($0.lifecycle, $0.write)
            }
        }

        func matches(lifecycle: UInt64, write: UInt64) -> Bool {
            state.withLock { $0.lifecycle == lifecycle && $0.write == write }
        }
    }

    private let keychain: KeychainManagerProtocol
    private let fileStore: AppSupportFileStore
    private let encryptionKeychainKey: String
    private let logLabel: String
    private let logCategory: OSLog

    private var cachedKey: SymmetricKey?
    private(set) var loadUnavailable = false
    private(set) var isInitialLoadPending = false
    private var needsPersistAfterLoad = false
    private let gate = GenerationGate()

    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        subdirectory: String,
        fileName: String,
        protection: AppSupportFileProtection = .untilFirstUserAuthentication,
        encryptionKeychainKey: String,
        logLabel: String,
        logCategory: OSLog
    ) {
        self.keychain = keychain
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: subdirectory,
            fileName: fileName,
            protection: protection
        )
        self.encryptionKeychainKey = encryptionKeychainKey
        self.logLabel = logLabel
        self.logCategory = logCategory
    }

    func markNeedsPersistAfterLoad() {
        needsPersistAfterLoad = true
    }

    func loadSynchronously() -> Payload? {
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else {
            loadUnavailable = false
            return nil
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                loadUnavailable = false
            } else {
                loadUnavailable = true
                SecureLogger.warning("⚠️ \(logLabel) disk read unavailable at launch; deferring writes", category: .security)
            }
            return nil
        }
        switch keychain.getIdentityKeyWithResult(forKey: encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedKey = key
            do {
                let box = try ChaChaPoly.SealedBox(combined: sealedData)
                let plaintext = try ChaChaPoly.open(box, using: key)
                let decoded = try JSONDecoder().decode(Payload.self, from: plaintext)
                loadUnavailable = false
                return decoded
            } catch {
                loadUnavailable = false
                SecureLogger.warning("⚠️ Failed to open persisted \(logLabel); starting clean: \(error)", category: .security)
                fileStore.removeIgnoringErrors()
                return nil
            }
        case .itemNotFound, .success:
            loadUnavailable = false
            fileStore.removeIgnoringErrors()
            return nil
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            SecureLogger.warning("⚠️ \(logLabel) key unavailable at launch; deferring writes", category: .security)
            return nil
        }
    }

    private enum AsyncLoadOutcome: Sendable {
        case loaded(Payload, SymmetricKey)
        case empty
        case corrupt
        case unavailable
    }

    func loadAsynchronously(
        onLoaded: @escaping @MainActor (Payload) -> Void,
        isStoreEmpty: @escaping @MainActor () -> Bool,
        flushSnapshot: @escaping @MainActor () -> (payload: Payload, isEmpty: Bool),
        onSettled: (@MainActor (_ didLoadPayload: Bool) -> Void)? = nil
    ) {
        guard fileStore.fileURL != nil else { return }
        let expectedLifecycle = gate.currentLifecycle()
        isInitialLoadPending = true
        let keychainRef = keychain
        let keyAccount = encryptionKeychainKey
        let store = fileStore
        let generationGate = gate
        let label = logLabel

        fileStore.readRawAsync { [weak self] result in
            let outcome = Self.decodeOffMain(
                result: result,
                keychain: keychainRef,
                keyAccount: keyAccount,
                generationGate: generationGate,
                expectedLifecycle: expectedLifecycle
            )

            Task { @MainActor [weak self] in
                guard let self, self.gate.matchesLifecycle(expectedLifecycle) else { return }
                self.finishAsyncLoad(
                    outcome: outcome,
                    store: store,
                    generationGate: generationGate,
                    expectedLifecycle: expectedLifecycle,
                    label: label,
                    onLoaded: onLoaded,
                    isStoreEmpty: isStoreEmpty,
                    flushSnapshot: flushSnapshot,
                    onSettled: onSettled
                )
            }
        }
    }

    private nonisolated static func decodeOffMain(
        result: Result<Data?, Error>,
        keychain: KeychainManagerProtocol,
        keyAccount: String,
        generationGate: GenerationGate,
        expectedLifecycle: UInt64
    ) -> AsyncLoadOutcome {
        guard generationGate.matchesLifecycle(expectedLifecycle) else { return .empty }
        switch result {
        case .success(nil):
            return .empty
        case .success(let sealedData?):
            switch keychain.getIdentityKeyWithResult(forKey: keyAccount) {
            case .success(let keyData) where keyData.count == 32:
                let key = SymmetricKey(data: keyData)
                do {
                    let box = try ChaChaPoly.SealedBox(combined: sealedData)
                    let plaintext = try ChaChaPoly.open(box, using: key)
                    let decoded = try JSONDecoder().decode(Payload.self, from: plaintext)
                    return .loaded(decoded, key)
                } catch {
                    return .corrupt
                }
            case .itemNotFound, .success:
                return .corrupt
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                return .unavailable
            }
        case .failure(let error):
            return AppSupportFileStore.isMissingFileError(error) ? .empty : .unavailable
        }
    }

    private func finishAsyncLoad(
        outcome: AsyncLoadOutcome,
        store: AppSupportFileStore,
        generationGate: GenerationGate,
        expectedLifecycle: UInt64,
        label: String,
        onLoaded: @MainActor (Payload) -> Void,
        isStoreEmpty: @MainActor () -> Bool,
        flushSnapshot: @MainActor () -> (payload: Payload, isEmpty: Bool),
        onSettled: (@MainActor (_ didLoadPayload: Bool) -> Void)?
    ) {
        isInitialLoadPending = false
        let shouldFlush = needsPersistAfterLoad
        needsPersistAfterLoad = false
        var didLoadPayload = false
        switch outcome {
        case .loaded(let decoded, let key):
            cachedKey = key
            loadUnavailable = false
            onLoaded(decoded)
            didLoadPayload = true
        case .empty:
            loadUnavailable = false
        case .corrupt:
            loadUnavailable = false
            if isStoreEmpty() {
                store.removeOffMain {
                    generationGate.matchesLifecycle(expectedLifecycle)
                }
            }
        case .unavailable:
            loadUnavailable = true
            SecureLogger.warning("⚠️ \(label) unavailable at async launch; deferring writes", category: .security)
        }
        if shouldFlush && !loadUnavailable {
            let snapshot = flushSnapshot()
            persist(snapshot.payload, isEmpty: snapshot.isEmpty)
        }
        onSettled?(didLoadPayload)
    }

    func persist(_ payload: Payload, isEmpty: Bool) {
        guard fileStore.fileURL != nil, !loadUnavailable else { return }
        if isInitialLoadPending {
            needsPersistAfterLoad = true
            return
        }
        let (expectedLifecycle, expectedWrite) = gate.bumpWrite()
        let generationGate = gate
        let shouldExecute: @Sendable () -> Bool = {
            generationGate.matches(lifecycle: expectedLifecycle, write: expectedWrite)
        }
        if isEmpty {
            fileStore.removeOffMain(shouldExecute: shouldExecute)
            return
        }
        guard let key = loadOrCreateEncryptionKey() else { return }
        let store = fileStore
        let label = logLabel
        let category = logCategory
        AppSupportFileStore.performOffMain {
            guard shouldExecute() else { return }
            do {
                let plaintext = try JSONEncoder().encode(payload)
                guard shouldExecute() else { return }
                let sealed = try ChaChaPoly.seal(plaintext, using: key).combined
                guard shouldExecute() else { return }
                try store.writeRaw(sealed)
            } catch {
                SecureLogger.error("Failed to persist \(label): \(error)", category: category)
            }
        }
    }

    func wipe() {
        gate.bumpLifecycle()
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        loadUnavailable = false
        cachedKey = nil
        _ = keychain.deleteIdentityKey(forKey: encryptionKeychainKey)
        fileStore.removeIgnoringErrors()
    }

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
        if let cachedKey {
            return cachedKey
        }
        switch keychain.getIdentityKeyWithResult(forKey: encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedKey = key
            return key
        case .itemNotFound, .success:
            var bytes = Data(count: 32)
            let status = bytes.withUnsafeMutableBytes { buf -> OSStatus in
                guard let base = buf.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, 32, base)
            }
            defer {
                let count = bytes.count
                bytes.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress {
                        _ = memset_s(base, count, 0, count)
                    }
                }
            }
            guard status == errSecSuccess,
                  keychain.saveIdentityKey(bytes, forKey: encryptionKeychainKey) else {
                return nil
            }
            let key = SymmetricKey(data: bytes)
            cachedKey = key
            return key
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            return nil
        }
    }
}
