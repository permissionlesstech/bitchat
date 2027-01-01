//
// GossipArchivePrivacyTests.swift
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

/// End-to-end BLEMeshEngine archive privacy and lifecycle checks.
@Suite("Gossip archive privacy")
@MainActor
struct GossipArchivePrivacyTests {
    private let sender = PeerID(str: "1122334455667788")

    private struct Harness {
        let keychain = MockKeychain()
        let center = NotificationCenter()
        let defaults: UserDefaults
        let dir: URL
        let fileURL: URL
        private let suiteName = "gossip-archive-privacy-\(UUID().uuidString)"
        init() throws {
            defaults = try #require(UserDefaults(suiteName: suiteName))
            dir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            fileURL = dir.appendingPathComponent("public-messages.json")
        }
        func launch() -> BLEMeshEngine {
            let traffic = BLERecentTrafficMonitor()
            let limiter = BLELogRateLimiter(defaultMinimumInterval: 5)
            let engine = BLEMeshEngine(
                linkLayer: BLELinkLayer(shouldInitializeBluetoothManagers: false, recentTrafficTracker: traffic, logRateLimiter: limiter),
                recentTrafficTracker: traffic, logRateLimiter: limiter, keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()), identityManager: MockIdentityManager(keychain),
                meshBackgroundEnabled: true, incomingFileStore: BLEIncomingFileStore(baseDirectory: dir.appendingPathComponent("media", isDirectory: true), persistenceEnabledProvider: { false }),
                startSuspendedForPanicRecovery: false, noiseHandshakeTimeout: TestConstants.unlosableInterval, noiseResponderHandshakeTimeout: TestConstants.unlosableInterval,
                engineScheduler: BLEEngineManualScheduler(), gossipArchive: GossipMessageArchive(fileURL: fileURL), userDefaults: defaults, notificationCenter: center
            )
            engine.restartGossipManager()
            return engine
        }
        func makePacket(sender: PeerID) throws -> BitchatPacket {
            BitchatPacket(type: MessageType.message.rawValue, senderID: try #require(Data(hexString: sender.id)), recipientID: nil, timestamp: UInt64(Date().timeIntervalSince1970 * 1000), payload: Data(UUID().uuidString.utf8), signature: nil, ttl: 1)
        }
        func cleanUp(_ engines: [BLEMeshEngine]) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            for engine in engines { engine.gossipSyncManager?.stopAndWipeSynchronously() }
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    @Test(arguments: [true, false], [true, false])
    func launchingWithHistoryOffDeletesTheOldFileAndSavesNothing(stealth: Bool, keychainFails: Bool) async throws {
        let h = try Harness()
        var engines: [BLEMeshEngine] = []
        defer { h.cleanUp(engines) }
        GossipMessageArchive(fileURL: h.fileURL).save([try #require(try h.makePacket(sender: sender).toBinaryData(padding: false))])
        if keychainFails { h.keychain.simulatedReadError = .accessDenied }
        if stealth { h.defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey) }
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.center)

        let engine = h.launch()
        engines.append(engine)
        let manager = try #require(engine.gossipSyncManager)
        manager._drainSyncQueue()
        #expect(!FileManager.default.fileExists(atPath: h.fileURL.path))

        manager.onPublicPacketSeen(try h.makePacket(sender: sender))
        #expect(await TestHelpers.waitUntil { manager._messageCount(for: sender) == 1 })
        manager._performMaintenanceSynchronously()
        #expect(!FileManager.default.fileExists(atPath: h.fileURL.path))

        // Unrelated settings notifications while already off must not write deletion intent or unlink.
        GossipMessageArchive(fileURL: h.fileURL).save([try #require(try h.makePacket(sender: sender).toBinaryData(padding: false))])
        PrivacyModeSettings.setHideAppSwitcherScreen(true, in: h.defaults, notificationCenter: h.center)
        manager._drainSyncQueue()
        #expect(h.defaults.object(forKey: GossipSyncManager.pendingArchiveDeletionKey) == nil)
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
    }

    @Test func deferredInitWipeFailureKeepsRefreshNeededAcrossRelaunchAndUnlock() async throws {
        let h = try Harness()
        var engines: [BLEMeshEngine] = []
        defer { h.cleanUp(engines) }
        GossipMessageArchive(fileURL: h.fileURL).save([try #require(try h.makePacket(sender: sender).toBinaryData(padding: false))])
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.dir.path)

        h.defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.center)
        let first = h.launch()
        engines.append(first)
        let firstManager = try #require(first.gossipSyncManager)
        firstManager._drainSyncQueue()
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
        #expect(h.defaults.bool(forKey: GossipSyncManager.pendingArchiveDeletionKey))
        firstManager.stop()

        // Relaunching in Everyday Mode retries deletion and never restores the stale file.
        PrivacyModeSettings.setMode(.everyday, in: h.defaults, notificationCenter: h.center)
        let second = h.launch()
        engines.append(second)
        let secondManager = try #require(second.gossipSyncManager)
        secondManager._drainSyncQueue()
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
        #expect(secondManager._messageCount(for: sender) == 0)

        // Making the directory writable allows foreground retry to clear pendingDeletion and resume archiving.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.dir.path)
        second.retryPendingIdentityReloadIfNeeded()
        #expect(await TestHelpers.waitUntil {
            !FileManager.default.fileExists(atPath: h.fileURL.path) && h.defaults.object(forKey: GossipSyncManager.pendingArchiveDeletionKey) == nil
        })
        secondManager.onPublicPacketSeen(try h.makePacket(sender: sender))
        #expect(await TestHelpers.waitUntil { secondManager._messageCount(for: sender) == 1 })
        secondManager._performMaintenanceSynchronously()
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
    }

    @Test func identityReloadPreservesArchiveWhileReplacementAndDeferredUnlockResetInPlace() async throws {
        let h = try Harness()
        var engines: [BLEMeshEngine] = []
        defer { h.cleanUp(engines) }
        let engine = h.launch()
        engines.append(engine)
        let manager = try #require(engine.gossipSyncManager)
        manager.onPublicPacketSeen(try h.makePacket(sender: sender))
        #expect(await TestHelpers.waitUntil { manager._messageCount(for: sender) == 1 })
        manager._performMaintenanceSynchronously()
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))

        engine.reloadIdentityFromKeychain(resetGossip: false)
        manager._drainSyncQueue()
        #expect(engine.gossipSyncManager === manager)
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
        #expect(manager._messageCount(for: sender) == 1)

        // Locked replacement writes pendingArchiveDeletionKey synchronously and resets again after unlock.
        let newNoise = Curve25519.KeyAgreement.PrivateKey()
        let newSigning = Curve25519.Signing.PrivateKey()
        #expect(h.keychain.saveIdentityKey(newNoise.rawRepresentation, forKey: "noiseStaticKey"))
        #expect(h.keychain.saveIdentityKey(newSigning.rawRepresentation, forKey: "ed25519SigningKey"))
        h.keychain.simulatedReadError = .deviceLocked
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.dir.path)
        engine.reloadIdentityFromKeychain(resetGossip: true)
        #expect(h.defaults.bool(forKey: GossipSyncManager.pendingArchiveDeletionKey))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.dir.path)
        manager._performMaintenanceSynchronously()
        #expect(!FileManager.default.fileExists(atPath: h.fileURL.path))
        #expect(manager._messageCount(for: sender) == 0)

        // Pre-retry traffic stays off disk even across an off-then-on toggle once Keychain reads succeed.
        h.keychain.simulatedReadError = nil
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.center)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: h.defaults, notificationCenter: h.center)
        manager.onPublicPacketSeen(try h.makePacket(sender: sender))
        #expect(await TestHelpers.waitUntil { manager._messageCount(for: sender) == 1 })
        manager._performMaintenanceSynchronously()
        #expect(!FileManager.default.fileExists(atPath: h.fileURL.path))
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.center)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: h.defaults, notificationCenter: h.center)
        manager.onPublicPacketSeen(try h.makePacket(sender: sender))
        manager.persistNow()
        engine.retryPendingIdentityReloadIfNeeded()
        #expect(await TestHelpers.waitUntil { manager._messageCount(for: sender) == 0 })
        #expect(engine.gossipSyncManager === manager)
        #expect(!FileManager.default.fileExists(atPath: h.fileURL.path))

        // After deferred reset completes, newly heard traffic persists again without lockout.
        engine.onEngine {}
        manager._drainSyncQueue()
        manager.onPublicPacketSeen(try h.makePacket(sender: sender))
        #expect(await TestHelpers.waitUntil { manager._messageCount(for: sender) == 1 })
        manager._performMaintenanceSynchronously()
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
    }

    @Test func stoppedEngineNeverCreatesManagerOnPrivacyOrUnlockRetryButStillWipesArchive() async throws {
        let h = try Harness()
        var engines: [BLEMeshEngine] = []
        defer { h.cleanUp(engines) }
        let engine = h.launch()
        engines.append(engine)
        engine.suspendForPanicReset()
        engine.completePanicReset(restartServices: false)
        #expect(engine.gossipSyncManager == nil)

        GossipMessageArchive(fileURL: h.fileURL).save([try #require(try h.makePacket(sender: sender).toBinaryData(padding: false))])
        h.defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.center)
        #expect(await TestHelpers.waitUntil { !FileManager.default.fileExists(atPath: h.fileURL.path) })
        #expect(engine.gossipSyncManager == nil)

        PrivacyModeSettings.setMode(.everyday, in: h.defaults, notificationCenter: h.center)
        engine.retryPendingIdentityReloadIfNeeded()
        #expect(engine.gossipSyncManager == nil)
    }

    @Test func unlockResolvingDisabledStillResumesWhenHistoryTurnedOn() async throws {
        let h = try Harness()
        var engines: [BLEMeshEngine] = []
        defer { h.cleanUp(engines) }
        let engine = h.launch()
        engines.append(engine)
        let manager = try #require(engine.gossipSyncManager)

        // Simulate unlock revealing saved history=false while cached setting was default true.
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: NotificationCenter())
        h.defaults.set(true, forKey: GossipSyncManager.pendingArchiveDeletionKey)
        engine.retryPendingIdentityReloadIfNeeded()
        manager._drainSyncQueue()

        // Explicitly turning history back on without relaunch must refresh out of .disabled.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: h.defaults, notificationCenter: h.center)
        manager._drainSyncQueue()
        manager.onPublicPacketSeen(try h.makePacket(sender: sender))
        #expect(await TestHelpers.waitUntil { manager._messageCount(for: sender) == 1 })
        manager._performMaintenanceSynchronously()
        #expect(FileManager.default.fileExists(atPath: h.fileURL.path))
    }
}
