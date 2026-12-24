//
// OpenedCourierMailStoreTests.swift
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

struct OpenedCourierMailStoreTests {
    private let sender = Data(repeating: 0xA1, count: 32)
    private let otherSender = Data(repeating: 0xB2, count: 32)

    private func makeStore(_ keychain: MockKeychain, keyByte: UInt8 = 7) -> OpenedCourierMailStore {
        OpenedCourierMailStore(
            keychain: keychain,
            digestKey: SymmetricKey(data: Data(repeating: keyByte, count: 32))
        )
    }

    private func storedRecord(_ keychain: MockKeychain) -> Data? {
        keychain.getIdentityKey(forKey: OpenedCourierMailStore.keychainKey)
    }

    @Test func messageOpensOnceAlsoAfterTheStoreIsLoadedAgain() {
        let keychain = MockKeychain()
        let store = makeStore(keychain)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))

        let reloaded = makeStore(keychain)
        #expect(!reloaded.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        // Another message, and the same ID from another sender, are new.
        #expect(reloaded.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(reloaded.recordFirstOpen(senderStaticKey: otherSender, messageID: "m1"))
    }

    @Test func recordHasOneSizeHoweverMuchMailWasOpened() throws {
        let keychain = MockKeychain()
        let store = makeStore(keychain)
        #expect(storedRecord(keychain) == nil)

        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        let afterOne = try #require(storedRecord(keychain))
        for index in 2...20 {
            #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m\(index)"))
        }
        let afterTwenty = try #require(storedRecord(keychain))

        #expect(afterOne.count == OpenedCourierMailStore.Policy.serializedBytes)
        #expect(afterTwenty.count == OpenedCourierMailStore.Policy.serializedBytes)
        // Unused slots are not left empty, so used ones do not stand out.
        let emptySlot = Data(count: OpenedCourierMailStore.Policy.digestLength)
        #expect(afterOne.dropFirst(2).range(of: emptySlot) == nil)
    }

    @Test func recordIsOfNoUseUnderAnotherIdentityKey() {
        let keychain = MockKeychain()
        #expect(makeStore(keychain, keyByte: 7).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(makeStore(keychain, keyByte: 8).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
    }

    @Test func oldestMessageIsForgottenWhenTheRecordIsFull() {
        let keychain = MockKeychain()
        let store = makeStore(keychain)
        let capacity = OpenedCourierMailStore.Policy.capacity
        for index in 0..<capacity {
            #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m\(index)"))
        }
        // Full: every message is still known, to this store and to the next.
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m0"))
        #expect(!makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m\(capacity - 1)"))

        // One more pushes out the oldest and nothing else.
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "one-more"))
        let reloaded = makeStore(keychain)
        #expect(!reloaded.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(!reloaded.recordFirstOpen(senderStaticKey: sender, messageID: "one-more"))
        #expect(reloaded.recordFirstOpen(senderStaticKey: sender, messageID: "m0"))
    }

    @Test func unreadableKeychainNeitherLosesNorReplacesTheRecord() throws {
        let keychain = MockKeychain()
        #expect(makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        let before = try #require(storedRecord(keychain))

        // The keychain cannot be read: this launch still dedups in memory.
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = [OpenedCourierMailStore.keychainKey]
        let store = makeStore(keychain)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))

        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        #expect(storedRecord(keychain) == before)

        // Readable again: the stored record counts, and "m2" joins it.
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(!makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
    }

    @Test func failedSaveIsTriedAgainOnTheNextCopy() {
        let keychain = MockKeychain()
        let store = makeStore(keychain)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(storedRecord(keychain) == nil)

        // A second copy is not new mail, but it saves the record.
        keychain.simulatedIdentitySaveFailure = false
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(!makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))

        // A saved record is not written again for each copy.
        let saves = keychain.saveIdentityKeyCallCount
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(keychain.saveIdentityKeyCallCount == saves)
    }

    @Test func wipeAlsoForgetsAFailedSave() {
        let keychain = MockKeychain()
        let store = makeStore(keychain)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        keychain.simulatedIdentitySaveFailure = false
        store.wipe()

        // Nothing is loaded now, so a second copy must not save a record.
        keychain.simulatedReadError = .deviceLocked
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        keychain.simulatedReadError = nil
        #expect(storedRecord(keychain) == nil)
    }

    @Test func wipeRemovesTheRecord() {
        let keychain = MockKeychain()
        let store = makeStore(keychain)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(storedRecord(keychain) != nil)

        store.wipe()

        #expect(storedRecord(keychain) == nil)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
    }
}
