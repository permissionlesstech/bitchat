//
// SealedFileStoreTests.swift
// bitchatTests
//
// Unit tests for SealedFileStore key resolution, fail-closed locked-boot
// behavior, sealed envelope compatibility, and zero-overwrite secure delete.
//
// This is free and unencumbered software released into the public domain.
//

import BitNostrCore
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("SealedFileStore")
struct SealedFileStoreTests {
    private struct SamplePayload: Codable, Equatable {
        let name: String
        let count: Int
    }

    private func makeTempFileURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SealedFileStoreTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test("loadOrCreateKey creates, caches, and reuses 32-byte key")
    func loadOrCreateKeyRoundtrip() {
        let keychain = MockKeychain()
        var cached: SymmetricKey?
        var unavailableCalled = false

        let first = SealedFileStore.loadOrCreateKey(
            in: keychain,
            key: "sealedStoreTestKey",
            cached: &cached,
            onUnavailable: { unavailableCalled = true }
        )
        #expect(first != nil)
        #expect(cached != nil)
        #expect(!unavailableCalled)
        #expect(keychain.saveIdentityKeyCallCount == 1)

        var secondCached: SymmetricKey?
        let reloaded = SealedFileStore.loadOrCreateKey(
            in: keychain,
            key: "sealedStoreTestKey",
            cached: &secondCached,
            onUnavailable: { unavailableCalled = true }
        )
        #expect(reloaded == first)
        #expect(keychain.saveIdentityKeyCallCount == 1)
    }

    @Test("loadOrCreateKey fails closed when Keychain is deviceLocked")
    func loadOrCreateKeyFailsClosedWhenLocked() {
        let keychain = MockKeychain()
        keychain.simulatedReadError = .deviceLocked
        var cached: SymmetricKey?
        var unavailableCalled = false

        let key = SealedFileStore.loadOrCreateKey(
            in: keychain,
            key: "lockedStoreKey",
            cached: &cached,
            onUnavailable: { unavailableCalled = true }
        )
        #expect(key == nil)
        #expect(cached == nil)
        #expect(unavailableCalled)
        #expect(keychain.saveIdentityKeyCallCount == 0)
    }

    @Test("readAndOpenJSON handles empty, loaded, corrupt, and locked Keychain")
    func readAndOpenJSONOutcomes() throws {
        let fileURL = makeTempFileURL("sample.sealed")
        defer { cleanup(fileURL) }
        let appStore = AppSupportFileStore(
            persistsToDisk: true,
            fileURL: fileURL,
            subdirectory: "tests",
            fileName: "sample.sealed",
            protection: .untilFirstUserAuthentication
        )
        let magic = Data("SM01".utf8)
        let aad = Data("sealed-store-aad".utf8)
        let store = SealedFileStore(
            fileStore: appStore,
            keychainKey: "sampleStoreKey",
            magic: magic,
            aad: aad,
            fallbackToEmptyAAD: false
        )
        let keychain = MockKeychain()

        // Missing file -> .empty
        switch store.readAndOpenJSON(SamplePayload.self, keychain: keychain) {
        case .empty:
            break
        default:
            Issue.record("Expected .empty when file is absent")
        }

        // Write sealed payload
        var cached: SymmetricKey?
        let key = try #require(
            SealedFileStore.loadOrCreateKey(in: keychain, key: store.keychainKey, cached: &cached, onUnavailable: {})
        )
        let payload = SamplePayload(name: "alpha", count: 7)
        let sealed = try store.sealJSON(payload, using: key)
        #expect(sealed.starts(with: magic))
        try appStore.writeRaw(sealed)

        // Normal read -> .loaded
        switch store.readAndOpenJSON(SamplePayload.self, keychain: keychain) {
        case .loaded(let decoded, let loadedKey):
            #expect(decoded == payload)
            #expect(loadedKey == key)
        default:
            Issue.record("Expected .loaded for valid sealed file")
        }

        // Damaged ciphertext while the key still exists -> .corrupt
        var damaged = sealed
        damaged[damaged.count - 1] ^= 0x01
        try appStore.writeRaw(damaged)
        switch store.readAndOpenJSON(SamplePayload.self, keychain: keychain) {
        case .corrupt:
            break
        default:
            Issue.record("Expected .corrupt for damaged ciphertext")
        }
        try appStore.writeRaw(sealed)

        // Locked Keychain -> .unavailable (never reports .corrupt)
        keychain.simulatedReadError = .deviceLocked
        switch store.readAndOpenJSON(SamplePayload.self, keychain: keychain) {
        case .unavailable:
            break
        default:
            Issue.record("Expected .unavailable when Keychain is locked")
        }

        // Missing Keychain key next to existing ciphertext -> .corrupt
        keychain.simulatedReadError = nil
        _ = keychain.deleteIdentityKey(forKey: store.keychainKey)
        switch store.readAndOpenJSON(SamplePayload.self, keychain: keychain) {
        case .corrupt:
            break
        default:
            Issue.record("Expected .corrupt when Keychain key is missing")
        }
    }

    @Test("openAsyncReadResult preserves fallbackToEmptyAAD legacy compatibility")
    func openAsyncReadResultSupportsLegacyEmptyAAD() throws {
        let fileURL = makeTempFileURL("legacy.sealed")
        defer { cleanup(fileURL) }
        let appStore = AppSupportFileStore(
            persistsToDisk: true,
            fileURL: fileURL,
            subdirectory: "tests",
            fileName: "legacy.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = SealedFileStore(
            fileStore: appStore,
            keychainKey: "legacyAADKey",
            aad: Data("v2-domain-aad".utf8),
            fallbackToEmptyAAD: true
        )
        let keychain = MockKeychain()
        var cached: SymmetricKey?
        let key = try #require(
            SealedFileStore.loadOrCreateKey(in: keychain, key: store.keychainKey, cached: &cached, onUnavailable: {})
        )

        // Seal using legacy empty AAD
        let expected = SamplePayload(name: "legacy", count: 99)
        let legacyCiphertext = try SealedEnvelopeCodec.sealJSON(expected, using: key)

        switch store.openAsyncReadResult(.success(legacyCiphertext), as: SamplePayload.self, keychain: keychain) {
        case .loaded(let decoded, _):
            #expect(decoded == expected)
        default:
            Issue.record("Expected legacy empty-AAD ciphertext to decode cleanly")
        }

        // Non-ENOENT disk error -> .unavailable
        let eperm = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        switch store.openAsyncReadResult(.failure(eperm), as: SamplePayload.self, keychain: keychain) {
        case .unavailable:
            break
        default:
            Issue.record("Expected .unavailable for non-missing file read error")
        }
    }

    @Test("secureDeleteFile overwrites and removes existing file and tolerates missing file")
    func secureDeleteFileOverwritesAndRemovesTarget() throws {
        let fileURL = makeTempFileURL("shred-me.dat")
        defer { cleanup(fileURL) }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Longer than one 64 KiB chunk, so the overwrite needs a full and a partial write.
        let size = 64 * 1024 + 5
        try Data(repeating: 0xAB, count: size).write(to: fileURL)
        // A second hard link keeps the file contents readable after the delete.
        let linkURL = fileURL.deletingLastPathComponent().appendingPathComponent("link.dat")
        try FileManager.default.linkItem(at: fileURL, to: linkURL)

        SealedFileStore.secureDeleteFile(at: fileURL)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(try Data(contentsOf: linkURL) == Data(count: size))

        // Second call on missing file is a clean no-op
        SealedFileStore.secureDeleteFile(at: fileURL)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }
}
