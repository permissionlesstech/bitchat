//
// KeychainSymmetricKey.swift
// bitchat
//
// Shared 256-bit SymmetricKey lookup, creation, and memory-wiping helpers
// for Keychain-backed ChaChaPoly persistence stores.
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation

enum KeychainSymmetricKey {
    enum ReadOutcome {
        case available(SymmetricKey)
        case missing
        case invalidLength
        case unavailable
    }

    static let byteCount = 32

    /// Reads a 256-bit symmetric key from `keychain` without creating one if absent.
    static func read(
        from keychain: KeychainManagerProtocol,
        forKey key: String
    ) -> ReadOutcome {
        switch keychain.getIdentityKeyWithResult(forKey: key) {
        case .success(let data):
            guard data.count == byteCount else { return .invalidLength }
            return .available(SymmetricKey(data: data))
        case .itemNotFound:
            return .missing
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            return .unavailable
        }
    }

    /// Reads a 256-bit symmetric key from `keychain`, generating and persisting a
    /// fresh 256-bit key when absent (or malformed if `replaceInvalidLength` is true).
    static func loadOrCreate(
        from keychain: KeychainManagerProtocol,
        forKey key: String,
        replaceInvalidLength: Bool = true
    ) -> ReadOutcome {
        switch read(from: keychain, forKey: key) {
        case .available(let symmetricKey):
            return .available(symmetricKey)
        case .invalidLength where !replaceInvalidLength:
            return .invalidLength
        case .missing, .invalidLength:
            let newKey = SymmetricKey(size: .bits256)
            var raw = newKey.withUnsafeBytes { Data($0) }
            defer { wipe(&raw) }
            switch keychain.saveIdentityKeyWithResult(raw, forKey: key) {
            case .success:
                return .available(newKey)
            case .deviceLocked:
                return .unavailable
            case .duplicateItem, .accessDenied, .storageFull, .otherError:
                return .missing
            }
        case .unavailable:
            return .unavailable
        }
    }

    /// Generates a fresh 256-bit symmetric key and persists it in `keychain`.
    static func createAndSave(
        in keychain: KeychainManagerProtocol,
        forKey key: String
    ) -> SymmetricKey? {
        let newKey = SymmetricKey(size: .bits256)
        var raw = newKey.withUnsafeBytes { Data($0) }
        defer { wipe(&raw) }
        guard case .success = keychain.saveIdentityKeyWithResult(raw, forKey: key) else {
            return nil
        }
        return newKey
    }

    /// Overwrites `data` in place with zeros before releasing its backing buffer.
    static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
        data = Data()
    }
}
