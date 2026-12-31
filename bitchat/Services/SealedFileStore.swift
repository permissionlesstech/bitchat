//
// SealedFileStore.swift
// bitchat
//
// Shared ChaCha20-Poly1305 disk persistence helper unifying Keychain symmetric-key
// lookup/creation (with fail-closed locked-boot handling), sealed envelope
// read/write over AppSupportFileStore, and zero-overwrite file deletion.
//
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import BitNostrCore
import CryptoKit
import Foundation

enum SealedKeyLookupResult: Sendable {
    case available(SymmetricKey)
    case missing
    case unavailable
}

enum SealedLoadOutcome<Value> {
    case loaded(Value, SymmetricKey)
    case empty
    case corrupt
    case unavailable
}

struct SealedFileStore {
    let fileStore: AppSupportFileStore
    let keychainKey: String
    let magic: Data?
    let aad: Data?
    let fallbackToEmptyAAD: Bool

    init(
        fileStore: AppSupportFileStore,
        keychainKey: String,
        magic: Data? = nil,
        aad: Data? = nil,
        fallbackToEmptyAAD: Bool = false
    ) {
        self.fileStore = fileStore
        self.keychainKey = keychainKey
        self.magic = magic
        self.aad = aad
        self.fallbackToEmptyAAD = fallbackToEmptyAAD
    }

    static func lookupExistingKey(
        in keychain: KeychainManagerProtocol,
        key: String
    ) -> SealedKeyLookupResult {
        switch keychain.getIdentityKeyWithResult(forKey: key) {
        case .success(var keyData) where keyData.count == 32:
            defer { NostrEventCrypto.zeroize(&keyData) }
            return .available(SymmetricKey(data: keyData))
        case .itemNotFound, .success:
            return .missing
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            return .unavailable
        }
    }

    /// Resolves an existing 32-byte Keychain symmetric key or generates and stores
    /// a fresh one when definitively missing. Fails closed (invoking `onUnavailable`
    /// without creating or overwriting a key) on locked/transient Keychain errors.
    static func loadOrCreateKey(
        in keychain: KeychainManagerProtocol,
        key: String,
        cached: inout SymmetricKey?,
        onUnavailable: () -> Void
    ) -> SymmetricKey? {
        if let cached {
            return cached
        }
        switch lookupExistingKey(in: keychain, key: key) {
        case .available(let existing):
            cached = existing
            return existing
        case .missing:
            let created = SymmetricKey(size: .bits256)
            var raw = created.withUnsafeBytes { Data($0) }
            defer { NostrEventCrypto.zeroize(&raw) }
            guard case .success = keychain.saveIdentityKeyWithResult(raw, forKey: key) else {
                return nil
            }
            cached = created
            return created
        case .unavailable:
            onUnavailable()
            return nil
        }
    }

    /// Overwrites the current file with zeros and fsyncs before unlinking.
    /// Best effort: each save replaces the file, so older versions are not
    /// overwritten, and flash storage can keep old blocks.
    nonisolated static func secureDeleteFile(at url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if let handle = try? FileHandle(forUpdating: url) {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0 {
                let zeroChunk = Data(count: min(size, 64 * 1024))
                var remaining = size
                try? handle.seek(toOffset: 0)
                while remaining > 0 {
                    let count = min(remaining, zeroChunk.count)
                    try? handle.write(contentsOf: count == zeroChunk.count ? zeroChunk : zeroChunk.prefix(count))
                    remaining -= count
                }
                try? handle.synchronize()
            }
            try? handle.close()
        }
        try? fm.removeItem(at: url)
    }

    func sealJSON<T: Encodable>(
        _ value: T,
        using key: SymmetricKey
    ) throws -> Data {
        try SealedEnvelopeCodec.sealJSON(
            value,
            using: key,
            magic: magic,
            aad: aad
        )
    }

    func openJSON<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        using key: SymmetricKey
    ) throws -> T {
        try SealedEnvelopeCodec.openJSON(
            type,
            from: data,
            using: key,
            magic: magic,
            aad: aad,
            fallbackToEmptyAAD: fallbackToEmptyAAD
        )
    }

    /// Synchronously drains pending writes, reads the file, resolves the Keychain
    /// key without creating one, and opens + decodes the sealed JSON envelope.
    func readAndOpenJSON<T: Decodable>(
        _ type: T.Type,
        keychain: KeychainManagerProtocol
    ) -> SealedLoadOutcome<T> {
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL else {
            return .empty
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
        } catch where AppSupportFileStore.isMissingFileError(error) {
            return .empty
        } catch {
            return .unavailable
        }
        return openSealedPayload(sealedData, as: type, keychain: keychain)
    }

    /// Decodes the raw result of an `AppSupportFileStore.readRawAsync` callback
    /// using the store's Keychain key and envelope configuration.
    func openAsyncReadResult<T: Decodable>(
        _ result: Result<Data?, Error>,
        as type: T.Type,
        keychain: KeychainManagerProtocol
    ) -> SealedLoadOutcome<T> {
        switch result {
        case .success(nil):
            return .empty
        case .success(let sealedData?):
            return openSealedPayload(sealedData, as: type, keychain: keychain)
        case .failure(let error):
            return AppSupportFileStore.isMissingFileError(error) ? .empty : .unavailable
        }
    }

    private func openSealedPayload<T: Decodable>(
        _ sealedData: Data,
        as type: T.Type,
        keychain: KeychainManagerProtocol
    ) -> SealedLoadOutcome<T> {
        switch Self.lookupExistingKey(in: keychain, key: keychainKey) {
        case .available(let key):
            do {
                let decoded = try openJSON(type, from: sealedData, using: key)
                return .loaded(decoded, key)
            } catch {
                return .corrupt
            }
        case .missing:
            return .corrupt
        case .unavailable:
            return .unavailable
        }
    }
}
