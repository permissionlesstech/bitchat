//
// MessageOutboxStoreTests.swift
// bitchatTests
//
// Tests for the encrypted-at-rest outbox persistence.
//

import Testing
#if os(macOS)
import AppKit
#endif
import Foundation
import BitFoundation
@testable import bitchat

struct MessageOutboxStoreTests {

    private func makeTempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("outbox-\(UUID().uuidString).sealed")
    }

    private func makeMessage(_ id: String, content: String = "hello") -> MessageOutboxStore.QueuedMessage {
        MessageOutboxStore.QueuedMessage(
            content: content,
            nickname: "peer",
            messageID: id,
            timestamp: Date(timeIntervalSince1970: 1_750_000_000),
            sendAttempts: 2,
            depositedCourierKeys: [Data(repeating: 0xC1, count: 32)]
        )
    }

    @Test func roundTripAcrossInstances() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")

        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        store.save([peerID: [makeMessage("m1")]])

        // Same keychain (encryption key) reads it back, fields intact.
        let reloaded = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(reloaded[peerID]?.count == 1)
        #expect(reloaded[peerID]?.first?.messageID == "m1")
        #expect(reloaded[peerID]?.first?.sendAttempts == 2)
        #expect(reloaded[peerID]?.first?.depositedCourierKeys.count == 1)
    }

    @Test func contentIsNotPlaintextOnDisk() throws {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MessageOutboxStore(keychain: MockKeychain(), fileURL: fileURL)
        store.save([PeerID(str: "0000000000000001"): [makeMessage("m1", content: "very secret message")]])

        let raw = try Data(contentsOf: fileURL)
        #expect(!raw.isEmpty)
        // Sealed bytes must not contain the message plaintext.
        #expect(raw.range(of: Data("very secret message".utf8)) == nil)
    }

    @Test func loadWithoutKeyReturnsEmpty() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MessageOutboxStore(keychain: MockKeychain(), fileURL: fileURL)
        store.save([PeerID(str: "0000000000000001"): [makeMessage("m1")]])

        // A different keychain (fresh device / wiped key) cannot read the file.
        let other = MessageOutboxStore(keychain: MockKeychain(), fileURL: fileURL)
        #expect(other.load().isEmpty)
    }

    @Test func permanentlyMissingDeviceKeyDiscardsOrphanAndNewSavesSurviveRelaunch() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")

        MessageOutboxStore(keychain: keychain, fileURL: fileURL)
            .save([peerID: [makeMessage("orphaned")]])
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Models a device restore: Application Support brought the sealed
        // file across, but its AfterFirstUnlockThisDeviceOnly key cannot.
        keychain.deleteAll(service: "chat.bitchat.outbox")
        let restored = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        #expect(restored.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        restored.save([peerID: [makeMessage("fresh")]])
        let relaunched = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(relaunched[peerID]?.map(\.messageID) == ["fresh"])
    }

    @Test func temporarilyLockedKeyDoesNotDiscardDurableSnapshot() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")

        MessageOutboxStore(keychain: keychain, fileURL: fileURL)
            .save([peerID: [makeMessage("durable")]])
        let durableBytes = try? Data(contentsOf: fileURL)

        keychain.simulatedGenericReadError = .deviceLocked
        let restored = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        #expect(restored.load().isEmpty)
        #expect((try? Data(contentsOf: fileURL)) == durableBytes)

        keychain.simulatedGenericReadError = nil
        let recovered = restored.retryDeferredLoad()
        #expect(recovered?[peerID]?.map(\.messageID) == ["durable"])
    }

    @Test @MainActor
    func panicWipeInvalidatesQueuedRecoveryCallback() async {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        MessageOutboxStore(keychain: keychain, fileURL: fileURL)
            .save([peerID: [makeMessage("durable")]])

        var protectedDataUnavailable = true
        let restored = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        #expect(restored.load().isEmpty)
        var deliveredRecoveries: [MessageOutboxStore.Snapshot] = []
        restored.setRecoveryHandler { deliveredRecoveries.append($0) }

        protectedDataUnavailable = false
        restored.retryDeferredLoad() // queues the handler onto MainActor
        restored.wipe() // invalidates it before the queued Task runs
        await Task.yield()

        #expect(deliveredRecoveries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor
    func wipeBetweenRecoveryUnlockAndNotificationDropsRecoveredSnapshot() async {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        MessageOutboxStore(keychain: keychain, fileURL: fileURL)
            .save([peerID: [makeMessage("durable")]])

        var protectedDataUnavailable = true
        var gapAction: (() -> Void)?
        let restored = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            },
            beforeRecoveryNotification: { gapAction?() }
        )
        #expect(restored.load().isEmpty)
        var deliveredRecoveries: [MessageOutboxStore.Snapshot] = []
        restored.setRecoveryHandler { deliveredRecoveries.append($0) }
        gapAction = { restored.wipe() }

        protectedDataUnavailable = false
        restored.retryDeferredLoad()
        await Task.yield()

        #expect(deliveredRecoveries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func deferredRemovalTombstoneFiltersUnseenDurableMessage() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        MessageOutboxStore(keychain: keychain, fileURL: fileURL)
            .save([peerID: [makeMessage("durable")]])

        var protectedDataUnavailable = true
        let restored = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        #expect(restored.load().isEmpty)
        restored.recordRemoval(messageID: "durable")
        restored.save([:])

        protectedDataUnavailable = false
        let recovered = restored.retryDeferredLoad()
        #expect(recovered?.isEmpty == true)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: fileURL).load().isEmpty)
    }

    @Test func deferredScopedRemovalTombstoneFiltersOnlySelectedPeer() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let acknowledgedPeer = PeerID(str: "0000000000000001")
        let otherPeer = PeerID(str: "0000000000000002")
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([
            acknowledgedPeer: [makeMessage("shared-id", content: "for acknowledged peer")],
            otherPeer: [makeMessage("shared-id", content: "for other peer")]
        ])

        var protectedDataUnavailable = true
        let restored = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        #expect(restored.load().isEmpty)
        restored.recordRemoval(messageID: "shared-id", for: [acknowledgedPeer])
        restored.save([:])

        protectedDataUnavailable = false
        let recovered = restored.retryDeferredLoad()
        #expect(recovered?[acknowledgedPeer] == nil)
        #expect(recovered?[otherPeer]?.map(\.messageID) == ["shared-id"])

        let relaunched = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(relaunched[acknowledgedPeer] == nil)
        #expect(relaunched[otherPeer]?.map(\.messageID) == ["shared-id"])
    }

    @Test func wipeRemovesFileAndKey() {
        let fileURL = makeTempURL()
        let keychain = MockKeychain()
        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        store.save([PeerID(str: "0000000000000001"): [makeMessage("m1")]])
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        store.wipe()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(store.load().isEmpty)
    }

    @Test func savingEmptyOutboxRemovesFile() {
        let fileURL = makeTempURL()
        let keychain = MockKeychain()
        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        let peerID = PeerID(str: "0000000000000001")
        store.save([peerID: [makeMessage("m1")]])
        store.save([peerID: []])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func protectedDataReadFailureDefersWriteAndMergesOnRecovery() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")

        let seed = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        seed.save([peerID: [makeMessage("durable")]])
        let durableBytes = try? Data(contentsOf: fileURL)

        var protectedDataUnavailable = true
        let restored = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        #expect(restored.load().isEmpty)
        restored.save([peerID: [makeMessage("during-wake")]])

        // The unreadable durable snapshot was not replaced by the partial
        // in-memory outbox from the locked restoration.
        #expect((try? Data(contentsOf: fileURL)) == durableBytes)

        protectedDataUnavailable = false
        let recovered = restored.retryDeferredLoad()
        #expect(Set(recovered?[peerID]?.map(\.messageID) ?? []) == ["durable", "during-wake"])

        let relaunched = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(Set(relaunched[peerID]?.map(\.messageID) ?? []) == ["durable", "during-wake"])
    }

    @Test func lockedWakeRemovalDoesNotResurrectPendingMessageOnRecovery() {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        MessageOutboxStore(keychain: keychain, fileURL: fileURL)
            .save([peerID: [makeMessage("durable")]])

        var protectedDataUnavailable = true
        let restored = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        #expect(restored.load().isEmpty)
        restored.save([peerID: [makeMessage("wake")]])
        // A later delivery ack produces the complete empty in-memory view.
        restored.save([:])

        protectedDataUnavailable = false
        let recovered = restored.retryDeferredLoad()
        #expect(recovered?[peerID]?.map(\.messageID) == ["durable"])
    }

    // MARK: - RAM-only key scrub

    private func makeIsolatedDefaults() throws -> (UserDefaults, String, NotificationCenter) {
        let suiteName = "outbox-key-scrub-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName, NotificationCenter())
    }

    private func storedKey(in keychain: MockKeychain) -> Data? {
        keychain.load(key: "outbox-encryption-key", service: "chat.bitchat.outbox")
    }

    @Test func failedKeyScrubSurvivesReopeningInEverydayMode() throws {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let (defaults, suiteName, center) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MockKeychain()
        let peer = PeerID(str: "0000000000000001")
        func open() throws -> MessageOutboxStore {
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            return MessageOutboxStore(keychain: keychain, fileURL: fileURL,
                               defaults: defaults, notificationCenter: center)
        }
        let oldKey: Data
        do {
            let store = try open()
            defer { withExtendedLifetime(store) {} }
            store.save([peer: [makeMessage("old")]])
            oldKey = try #require(storedKey(in: keychain))
            keychain.simulatedGenericDeleteFailure = true
            PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
            PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: center)
            store.save([peer: [makeMessage("held")]])
            try #require(store.hasDeferredDiskState)
            try #require(!FileManager.default.fileExists(atPath: fileURL.path))
        }
        keychain.simulatedGenericDeleteFailure = false
        let reopened = try open()
        try #require(reopened.load().isEmpty)
        reopened.save([peer: [makeMessage("new")]])
        let newKey = try #require(storedKey(in: keychain))
        #expect(newKey != oldKey)
        let finalStore = try open()
        #expect(finalStore.load()[peer]?.map(\.messageID) == ["new"])
        #expect(storedKey(in: keychain) == newKey)
    }

    /// A RAM-only scrub with a locked keychain leaves the old key behind.
    /// Back in Everyday Mode, new mail must not be sealed with that key.
    @Test func returningToEverydayAfterFailedKeyScrubSealsWithFreshKey() throws {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let (defaults, suiteName, center) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        let store = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: center
        )
        store.save([peerID: [makeMessage("before-ram-only")]])
        let oldKey = try #require(storedKey(in: keychain))

        keychain.simulatedGenericDeleteFailure = true
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(storedKey(in: keychain) == oldKey)

        keychain.simulatedGenericDeleteFailure = false
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: center)
        #expect(storedKey(in: keychain) == nil)

        store.save([peerID: [makeMessage("after-return")]])
        let newKey = try #require(storedKey(in: keychain))
        #expect(newKey != oldKey)
        let reloaded = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter()
        ).load()
        #expect(reloaded[peerID]?.map(\.messageID) == ["after-return"])
    }

    #if os(macOS)
    @MainActor @Test(arguments: [false, true])
    func macActivationRetriesDeferredMailOnlyWhilePersistenceIsEnabled(disableAgain: Bool) throws {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let (defaults, suiteName, center) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MockKeychain()
        let peer = PeerID(str: "0000000000000001")
        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL,
                                       defaults: defaults, notificationCenter: center)
        store.save([peer: [makeMessage("old")]])
        let oldKey = try #require(storedKey(in: keychain))
        keychain.simulatedGenericDeleteFailure = true
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        store.save([:]) // No earlier mail can expire and cause an incidental save.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: center)
        let router = MessageRouter(transports: [],
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false }),
            outboxStore: store)
        router.sendPrivate("hello", to: peer, recipientNickname: "Peer", messageID: "held")
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try #require(store.hasDeferredDiskState)
        try #require(storedKey(in: keychain) == oldKey)
        try #require(!FileManager.default.fileExists(atPath: fileURL.path))

        if disableAgain {
            PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        }
        keychain.simulatedGenericDeleteFailure = false
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        if disableAgain {
            #expect(storedKey(in: keychain) == nil)
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
            return
        }
        func reopenedIDs() -> [String] {
            MessageOutboxStore(keychain: keychain, fileURL: fileURL, defaults: defaults,
                               notificationCenter: NotificationCenter()).load()[peer]?.map(\.messageID) ?? []
        }
        #expect(!store.hasDeferredDiskState)
        #expect(reopenedIDs() == ["held"])
        let newKey = try #require(storedKey(in: keychain))
        #expect(newKey != oldKey)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(storedKey(in: keychain) == newKey)
    }
    #endif

    /// While the old key still cannot be deleted, Everyday saves wait instead
    /// of sealing with it. The first save after the delete works uses a new key.
    @Test func staleKeyNeverSealsEverydayMailWhileItsDeleteStillFails() throws {
        let fileURL = makeTempURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let (defaults, suiteName, center) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        let store = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: center
        )
        store.save([peerID: [makeMessage("before-ram-only")]])
        let oldKey = try #require(storedKey(in: keychain))

        keychain.simulatedGenericDeleteFailure = true
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: center)

        store.save([peerID: [makeMessage("held")]])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(storedKey(in: keychain) == oldKey)

        keychain.simulatedGenericDeleteFailure = false
        store.save([peerID: [makeMessage("held")]])
        let newKey = try #require(storedKey(in: keychain))
        #expect(newKey != oldKey)
        let reloaded = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter()
        ).load()
        #expect(reloaded[peerID]?.map(\.messageID) == ["held"])
    }
}
