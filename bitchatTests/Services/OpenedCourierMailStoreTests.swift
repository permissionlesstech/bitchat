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

/// Holds the retries a store schedules, so that a test runs them when it
/// chooses and none waits on a real timer.
private final class RetrySchedule: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    private var requestedDelays: [TimeInterval] = []

    /// Every delay asked for so far, oldest first.
    var delays: [TimeInterval] { lock.withLock { requestedDelays } }
    var waitingCount: Int { lock.withLock { waiting.count } }

    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable () -> Void) {
        lock.withLock {
            requestedDelays.append(delay)
            waiting.append(action)
        }
    }

    /// Runs the retries that wait now, not the ones they schedule in turn.
    /// Returns how many ran.
    @discardableResult
    func runWaiting() -> Int {
        let due = lock.withLock {
            defer { waiting.removeAll() }
            return waiting
        }
        due.forEach { $0() }
        return due.count
    }
}

struct OpenedCourierMailStoreTests {
    private let sender = Data(repeating: 0xA1, count: 32)
    private let otherSender = Data(repeating: 0xB2, count: 32)

    private func makeStore(
        _ keychain: MockKeychain,
        keyByte: UInt8 = 7,
        retries: RetrySchedule = RetrySchedule()
    ) -> OpenedCourierMailStore {
        OpenedCourierMailStore(
            keychain: keychain,
            digestKey: SymmetricKey(data: Data(repeating: keyByte, count: 32)),
            scheduleAfter: { delay, action in retries.schedule(after: delay, action) }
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

    @Test func failedSaveIsTriedAgainWithoutMoreMail() {
        let keychain = MockKeychain()
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(storedRecord(keychain) == nil)

        // The keychain still refuses: the retry fails and the next one waits.
        #expect(retries.runWaiting() == 1)
        #expect(storedRecord(keychain) == nil)

        // No more mail arrives. The first retry after the keychain accepts a
        // write stores the record, so the message is refused after a relaunch.
        keychain.simulatedIdentitySaveFailure = false
        #expect(retries.runWaiting() == 1)
        #expect(!makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))

        // Stored: no retry waits and nothing is written again.
        let saves = keychain.saveIdentityKeyCallCount
        #expect(retries.runWaiting() == 0)
        #expect(keychain.saveIdentityKeyCallCount == saves)
    }

    @Test func mailOpenedWhileTheKeychainCouldNotBeReadIsStoredWithoutMoreMail() throws {
        let keychain = MockKeychain()
        #expect(makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        let before = try #require(storedRecord(keychain))

        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = [OpenedCourierMailStore.keychainKey]
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))

        // Still unreadable: the retry writes nothing over the stored record
        // and the next one waits.
        let saves = keychain.saveIdentityKeyCallCount
        #expect(retries.runWaiting() == 1)
        #expect(keychain.saveIdentityKeyCallCount == saves)
        #expect(retries.waitingCount == 1)

        // Readable again, and no more mail arrives: the retry adds "m2" to
        // the stored record.
        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        #expect(storedRecord(keychain) == before)
        #expect(retries.runWaiting() == 1)
        let relaunched = makeStore(keychain)
        #expect(!relaunched.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(!relaunched.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(retries.runWaiting() == 0)
    }

    @Test func recordReadOnARetryIsSavedByALaterOneWhenItsSaveFails() {
        let keychain = MockKeychain()
        keychain.simulatedReadError = .deviceLocked
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))

        // Readable now, but the write is refused: one attempt, then wait.
        keychain.simulatedReadError = nil
        keychain.simulatedIdentitySaveFailure = true
        let saves = keychain.saveIdentityKeyCallCount
        #expect(retries.runWaiting() == 1)
        #expect(keychain.saveIdentityKeyCallCount == saves + 1)
        #expect(storedRecord(keychain) == nil)

        keychain.simulatedIdentitySaveFailure = false
        #expect(retries.runWaiting() == 1)
        #expect(!makeStore(keychain).recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(retries.runWaiting() == 0)
    }

    @Test func retriesOfAFailedSaveSlowDownToALimitAndNeverRunSideBySide() {
        let keychain = MockKeychain()
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        // More mail and a copy, while a retry waits, do not add a second one.
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(retries.waitingCount == 1)

        // Each failed retry schedules exactly one more, one save attempt each.
        let rounds = 12
        let saves = keychain.saveIdentityKeyCallCount
        for _ in 0..<rounds {
            #expect(retries.runWaiting() == 1)
        }
        #expect(keychain.saveIdentityKeyCallCount == saves + rounds)
        #expect(retries.waitingCount == 1)

        // The wait starts short, never gets shorter, and stops growing.
        let policy = OpenedCourierMailStore.Policy.self
        let delays = retries.delays
        #expect(delays.count == rounds + 1)
        #expect(delays.first == policy.firstRetryDelay)
        #expect(delays.last == policy.maxRetryDelay)
        #expect(zip(delays, delays.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(policy.firstRetryDelay > 0)

        // A save that failed after a good one starts with the short wait again.
        keychain.simulatedIdentitySaveFailure = false
        #expect(retries.runWaiting() == 1)
        #expect(retries.waitingCount == 0)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m3"))
        #expect(retries.delays.last == policy.firstRetryDelay)
    }

    @Test func retryDoesNothingOnceACopySavedTheRecord() {
        let keychain = MockKeychain()
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(retries.waitingCount == 1)

        // A copy saves the record before the retry runs.
        keychain.simulatedIdentitySaveFailure = false
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(storedRecord(keychain) != nil)

        let saves = keychain.saveIdentityKeyCallCount
        retries.runWaiting()
        #expect(keychain.saveIdentityKeyCallCount == saves)
        #expect(retries.waitingCount == 0)
    }

    @Test func wipeAlsoForgetsAFailedSave() {
        let keychain = MockKeychain()
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(retries.waitingCount == 1)
        keychain.simulatedIdentitySaveFailure = false
        store.wipe()

        // The retry that waited is cancelled: it does not touch the keychain,
        // so the wiped record does not come back.
        let reads = keychain.getIdentityKeyCallCount
        let saves = keychain.saveIdentityKeyCallCount
        retries.runWaiting()
        #expect(keychain.getIdentityKeyCallCount == reads)
        #expect(keychain.saveIdentityKeyCallCount == saves)
        #expect(retries.waitingCount == 0)
        #expect(storedRecord(keychain) == nil)

        // Nothing is loaded now, so a second copy must not save a record.
        keychain.simulatedReadError = .deviceLocked
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(!store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        keychain.simulatedReadError = nil
        #expect(storedRecord(keychain) == nil)
    }

    @Test func wipeAlsoForgetsMailThatWaitedForTheKeychain() {
        let keychain = MockKeychain()
        keychain.simulatedReadError = .deviceLocked
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        #expect(retries.waitingCount == 1)
        store.wipe()
        keychain.simulatedReadError = nil

        // The keychain can be read now, but the retry was cancelled.
        let reads = keychain.getIdentityKeyCallCount
        retries.runWaiting()
        #expect(keychain.getIdentityKeyCallCount == reads)
        #expect(retries.waitingCount == 0)
        #expect(storedRecord(keychain) == nil)
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
    }

    @Test func retryCancelledByAWipeDoesNotRunBesideANewerOne() {
        let keychain = MockKeychain()
        let retries = RetrySchedule()
        let store = makeStore(keychain, retries: retries)
        keychain.simulatedIdentitySaveFailure = true
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
        store.wipe()

        // Mail opened after the wipe has a retry of its own. The older one
        // adds no save attempt and no further retry to it.
        #expect(store.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(retries.waitingCount == 2)
        let saves = keychain.saveIdentityKeyCallCount
        retries.runWaiting()
        #expect(keychain.saveIdentityKeyCallCount == saves + 1)
        #expect(retries.waitingCount == 1)

        // And what it stores once it can is the mail opened after the wipe.
        keychain.simulatedIdentitySaveFailure = false
        #expect(retries.runWaiting() == 1)
        let relaunched = makeStore(keychain)
        #expect(!relaunched.recordFirstOpen(senderStaticKey: sender, messageID: "m2"))
        #expect(relaunched.recordFirstOpen(senderStaticKey: sender, messageID: "m1"))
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
