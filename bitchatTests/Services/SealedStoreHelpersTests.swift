//
// SealedStoreHelpersTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct SealedStoreHelpersTests {
    private struct SamplePayload: Codable, Equatable, Sendable {
        let name: String
        let count: Int
    }

    private func makeTempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("sealed-store-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("payload.sealed")
    }

    @Test func keychainSymmetricKeyReadAndLoadOrCreateClassifyStates() {
        let keychain = MockKeychain()
        let keyName = "test.symkey"

        if case .missing = KeychainSymmetricKey.read(from: keychain, forKey: keyName) {
        } else {
            Issue.record("Expected missing outcome for empty keychain")
        }

        _ = keychain.saveIdentityKey(Data([0x01, 0x02, 0x03]), forKey: keyName)
        if case .invalidLength = KeychainSymmetricKey.read(from: keychain, forKey: keyName) {
        } else {
            Issue.record("Expected invalidLength outcome for short key")
        }

        if case .invalidLength = KeychainSymmetricKey.loadOrCreate(
            from: keychain,
            forKey: keyName,
            replaceInvalidLength: false
        ) {
        } else {
            Issue.record("Expected invalidLength when replaceInvalidLength is false")
        }

        guard case .available(let created) = KeychainSymmetricKey.loadOrCreate(from: keychain, forKey: keyName) else {
            Issue.record("Expected loadOrCreate to replace invalid-length key")
            return
        }
        #expect(keychain.getIdentityKey(forKey: keyName)?.count == KeychainSymmetricKey.byteCount)

        guard case .available(let reloaded) = KeychainSymmetricKey.read(from: keychain, forKey: keyName) else {
            Issue.record("Expected read to return existing 32-byte key")
            return
        }
        #expect(created.withUnsafeBytes { Data($0) } == reloaded.withUnsafeBytes { Data($0) })

        for fault in [
            KeychainReadResult.deviceLocked,
            .authenticationFailed,
            .accessDenied,
            .otherError(-1)
        ] {
            keychain.simulatedReadError = fault
            if case .unavailable = KeychainSymmetricKey.read(from: keychain, forKey: keyName) {
            } else {
                Issue.record("Expected unavailable for fault \(fault)")
            }
        }
        keychain.simulatedReadError = nil
    }

    @Test func keychainSymmetricKeySaveErrorsAndWipe() {
        let keychain = MockKeychain()
        let keyName = "test.save"

        keychain.simulatedSaveError = .deviceLocked
        if case .unavailable = KeychainSymmetricKey.loadOrCreate(from: keychain, forKey: keyName) {
        } else {
            Issue.record("Expected unavailable when save reports deviceLocked")
        }

        keychain.simulatedSaveError = .accessDenied
        if case .missing = KeychainSymmetricKey.loadOrCreate(from: keychain, forKey: keyName) {
        } else {
            Issue.record("Expected missing when save fails with accessDenied")
        }
        #expect(KeychainSymmetricKey.createAndSave(in: keychain, forKey: keyName) == nil)

        keychain.simulatedSaveError = nil
        let created = KeychainSymmetricKey.createAndSave(in: keychain, forKey: keyName)
        #expect(created != nil)
        #expect(keychain.getIdentityKey(forKey: keyName)?.count == KeychainSymmetricKey.byteCount)

        var secret = Data(repeating: 0xAA, count: 32)
        KeychainSymmetricKey.wipe(&secret)
        #expect(secret.isEmpty)
    }

    @Test func sealedJSONRoundTripAndReadOutcomes() async throws {
        let keychain = MockKeychain()
        let keyName = "test.sealed.file"
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = AppSupportFileStore(
            persistsToDisk: true,
            fileURL: fileURL,
            subdirectory: "test",
            fileName: "payload.sealed",
            protection: .untilFirstUserAuthentication
        )

        // Missing file -> .empty (sync and async)
        if case .empty = store.readSealedJSON(SamplePayload.self, keychain: keychain, keyName: keyName) {
        } else {
            Issue.record("Expected .empty when file does not exist")
        }

        // Write sealed payload and verify both sync and async reads succeed
        guard case .available(let key) = KeychainSymmetricKey.loadOrCreate(from: keychain, forKey: keyName) else {
            Issue.record("Expected key creation to succeed")
            return
        }
        let expected = SamplePayload(name: "mesh", count: 42)
        let sealed = try AppSupportFileStore.sealJSON(expected, using: key, wipePlaintext: true)
        try store.writeRaw(sealed)

        if case .loaded(let decoded, _) = store.readSealedJSON(
            SamplePayload.self,
            keychain: keychain,
            keyName: keyName,
            wipePlaintext: true
        ) {
            #expect(decoded == expected)
        } else {
            Issue.record("Expected .loaded from readSealedJSON")
        }

        let asyncLoaded = await withCheckedContinuation { continuation in
            store.readSealedJSONAsync(SamplePayload.self, keychain: keychain, keyName: keyName, wipePlaintext: true) { outcome in
                continuation.resume(returning: outcome)
            }
        }
        if case .loaded(let decoded, _) = asyncLoaded {
            #expect(decoded == expected)
        } else {
            Issue.record("Expected .loaded from readSealedJSONAsync")
        }

        // Locked keychain -> .unavailable while file remains untouched
        keychain.simulatedReadError = .deviceLocked
        if case .unavailable = store.readSealedJSON(SamplePayload.self, keychain: keychain, keyName: keyName) {
        } else {
            Issue.record("Expected .unavailable when keychain is locked")
        }
        keychain.simulatedReadError = nil

        // Unreadable file error -> .unavailable
        let readError = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        if case .unavailable = store.readSealedJSON(
            SamplePayload.self,
            keychain: keychain,
            keyName: keyName,
            readData: { _ in throw readError }
        ) {
        } else {
            Issue.record("Expected .unavailable on EPERM file read")
        }

        // Missing key next to existing sealed ciphertext -> .corrupt
        _ = keychain.deleteIdentityKey(forKey: keyName)
        if case .corrupt = store.readSealedJSON(SamplePayload.self, keychain: keychain, keyName: keyName) {
        } else {
            Issue.record("Expected .corrupt when key is missing for existing ciphertext")
        }

        // Invalid ciphertext -> .corrupt
        _ = KeychainSymmetricKey.loadOrCreate(from: keychain, forKey: keyName)
        try store.writeRaw(Data("not-sealed".utf8))
        if case .corrupt = store.readSealedJSON(SamplePayload.self, keychain: keychain, keyName: keyName) {
        } else {
            Issue.record("Expected .corrupt for malformed ciphertext")
        }
    }
}
