//
// PrekeyBundleStoreTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
import CryptoKit
import BitFoundation
import os
@testable import bitchat

/// Sender-side cache of peers' verified prekey bundles: latest-wins ingest,
/// per-message prekey assignment (never reused across messages), expiry, and
/// the peer cap.
struct PrekeyBundleStoreTests {

    private func makeBundle(
        noiseKey: Data = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
        ids: [UInt32] = [0, 1, 2],
        generatedAt: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000),
        sealVersion: UInt8 = PrekeyBundle.currentSealVersion
    ) -> PrekeyBundle {
        PrekeyBundle(
            noiseStaticPublicKey: noiseKey,
            prekeys: ids.map { PrekeyBundle.Prekey(id: $0, publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation) },
            generatedAt: generatedAt,
            signature: Data(count: PrekeyBundle.signatureLength),
            sealVersion: sealVersion
        )
    }

    @Test func bundleFromAnOlderBuildIsNotSealedTo() {
        let store = PrekeyBundleStore(persistsToDisk: false)
        let noiseKey = Data(repeating: 0xB7, count: 32)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let old = makeBundle(noiseKey: noiseKey, generatedAt: nowMs, sealVersion: 1)
        #expect(store.ingest(old))
        // Nil makes the sender use static sealing, which every build can open.
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey) == nil)
        #expect(!store.hasUsableBundle(for: noiseKey))

        // The owner updates the app: same prekeys and `generatedAt`, new version.
        let updated = PrekeyBundle(
            noiseStaticPublicKey: noiseKey,
            prekeys: old.prekeys,
            generatedAt: nowMs,
            signature: old.signature
        )
        #expect(store.ingest(updated))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)?.id == 0)
        // A late copy of the old bundle does not undo that.
        #expect(!store.ingest(old))
        #expect(store.assignPrekey(messageID: "m2", recipientNoiseKey: noiseKey)?.id == 1)
    }

    @Test func ingestKeepsLatestByGeneratedAt() {
        let store = PrekeyBundleStore(persistsToDisk: false)
        let noiseKey = Data(repeating: 0xB0, count: 32)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        let old = makeBundle(noiseKey: noiseKey, ids: [0, 1], generatedAt: nowMs - 1000)
        let new = makeBundle(noiseKey: noiseKey, ids: [2, 3], generatedAt: nowMs)

        #expect(store.ingest(new))
        // Older (and equal) bundles never displace a newer one.
        #expect(!store.ingest(old))
        #expect(!store.ingest(new))

        let assigned = store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)
        #expect(assigned?.id == 2)
    }

    @Test func assignmentsConsumeDistinctPrekeysPerMessage() {
        let store = PrekeyBundleStore(persistsToDisk: false)
        let noiseKey = Data(repeating: 0xB1, count: 32)
        #expect(store.ingest(makeBundle(noiseKey: noiseKey, ids: [10, 11])))

        let first = store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)
        let second = store.assignPrekey(messageID: "m2", recipientNoiseKey: noiseKey)
        #expect(first?.id == 10)
        #expect(second?.id == 11)
        // Exhausted: fall back to static sealing.
        #expect(store.assignPrekey(messageID: "m3", recipientNoiseKey: noiseKey) == nil)
        #expect(!store.hasUsableBundle(for: noiseKey))
    }

    @Test func redepositOfSameMessageReusesItsPrekey() {
        let store = PrekeyBundleStore(persistsToDisk: false)
        let noiseKey = Data(repeating: 0xB2, count: 32)
        #expect(store.ingest(makeBundle(noiseKey: noiseKey, ids: [5, 6, 7])))

        let first = store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)
        let retry = store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)
        #expect(first?.id == retry?.id)
        #expect(first?.publicKey == retry?.publicKey)
        // Only one prekey was burned.
        let next = store.assignPrekey(messageID: "m2", recipientNoiseKey: noiseKey)
        #expect(next?.id == 6)
    }

    @Test func topUpBundleKeepsConsumptionStateForSurvivingIDs() {
        let store = PrekeyBundleStore(persistsToDisk: false)
        let noiseKey = Data(repeating: 0xB3, count: 32)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        #expect(store.ingest(makeBundle(noiseKey: noiseKey, ids: [0, 1], generatedAt: nowMs - 1000)))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)?.id == 0)

        // The owner topped up: ID 1 survives (still unconsumed on their side),
        // ID 0 rotated out, new IDs appear.
        #expect(store.ingest(makeBundle(noiseKey: noiseKey, ids: [1, 8, 9], generatedAt: nowMs)))
        // m1's assignment referenced a rotated-out ID; a re-deposit picks a
        // fresh one rather than sealing to a dead key.
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)?.id == 1)
        #expect(store.assignPrekey(messageID: "m2", recipientNoiseKey: noiseKey)?.id == 8)
    }

    @Test func expiredBundleIsNeverUsed() {
        var current = Date()
        let store = PrekeyBundleStore(persistsToDisk: false, now: { current })
        let noiseKey = Data(repeating: 0xB4, count: 32)
        #expect(store.ingest(makeBundle(noiseKey: noiseKey, generatedAt: UInt64(current.timeIntervalSince1970 * 1000))))
        #expect(store.hasUsableBundle(for: noiseKey))

        current = current.addingTimeInterval(PrekeyBundleStore.Limits.maxBundleAgeForSealingSeconds + 60)
        #expect(!store.hasUsableBundle(for: noiseKey))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey) == nil)
    }

    @Test func peerCapEvictsLeastRecentlyUpdated() {
        var current = Date()
        let store = PrekeyBundleStore(persistsToDisk: false, maxPeers: 2, now: { current })
        let keys = (0..<3).map { Data(repeating: UInt8(0xC0 + $0), count: 32) }

        for key in keys {
            #expect(store.ingest(makeBundle(noiseKey: key, generatedAt: UInt64(current.timeIntervalSince1970 * 1000))))
            current = current.addingTimeInterval(1)
        }
        // Oldest entry evicted; the two most recent survive.
        #expect(!store.hasUsableBundle(for: keys[0]))
        #expect(store.hasUsableBundle(for: keys[1]))
        #expect(store.hasUsableBundle(for: keys[2]))
    }

    @Test func persistsAcrossInstancesAndWipes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prekey-bundle-store-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = dir.appendingPathComponent("bundles.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let noiseKey = Data(repeating: 0xB5, count: 32)
        let first = PrekeyBundleStore(fileURL: fileURL)
        #expect(first.ingest(makeBundle(noiseKey: noiseKey, ids: [1, 2]), signingPublicKey: Data(repeating: 0x11, count: 32)))
        #expect(first.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)?.id == 1)

        // Consumption state survives a relaunch, so a restart can't reuse a prekey.
        let second = PrekeyBundleStore(fileURL: fileURL)
        #expect(second.assignPrekey(messageID: "m2", recipientNoiseKey: noiseKey)?.id == 2)

        second.wipe()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        let third = PrekeyBundleStore(fileURL: fileURL)
        #expect(!third.hasUsableBundle(for: noiseKey))
    }

    @Test func futureDatedBundleIsRejectedAndCannotBlockGenuineReplacement() {
        let current = Date(timeIntervalSince1970: 1_700_000_000)
        let store = PrekeyBundleStore(persistsToDisk: false, now: { current })
        let noiseKey = Data(repeating: 0xB6, count: 32)

        // Far-future generatedAt beyond clock skew is rejected at ingest.
        let futureMs = UInt64(
            (current.timeIntervalSince1970 + PrekeyBundleStore.Limits.maxFutureClockSkewSeconds + 60) * 1000
        )
        #expect(!store.ingest(makeBundle(noiseKey: noiseKey, ids: [99], generatedAt: futureMs)))
        #expect(!store.hasUsableBundle(for: noiseKey))

        // A genuine current bundle still ingests cleanly.
        let nowMs = UInt64(current.timeIntervalSince1970 * 1000)
        #expect(store.ingest(makeBundle(noiseKey: noiseKey, ids: [1, 2], generatedAt: nowMs)))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey)?.id == 1)
    }

    @Test func invalidatePurgesBundleWhenSigningKeyChanges() {
        let store = PrekeyBundleStore(persistsToDisk: false)
        let noiseKey = Data(repeating: 0xB7, count: 32)
        let oldSigningKey = Data(repeating: 0x11, count: 32)
        let newSigningKey = Data(repeating: 0x22, count: 32)

        #expect(store.ingest(makeBundle(noiseKey: noiseKey, ids: [1, 2]), signingPublicKey: oldSigningKey))
        #expect(store.hasUsableBundle(for: noiseKey))

        // Matching signing key preserves the cached bundle.
        store.invalidate(forNoiseKey: noiseKey, unlessSignedBy: oldSigningKey)
        #expect(store.hasUsableBundle(for: noiseKey))

        // Mismatched signing key purges the cached bundle.
        store.invalidate(forNoiseKey: noiseKey, unlessSignedBy: newSigningKey)
        #expect(!store.hasUsableBundle(for: noiseKey))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey) == nil)
    }

    @Test func legacyBundleWithoutSigningKeyIsDroppedAtLoad() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prekey-bundle-store-tests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = dir.appendingPathComponent("bundles.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        // An ingest without a signing key writes the same entry as a build
        // from before signing-key tracking: the field is missing on disk.
        let noiseKey = Data(repeating: 0xB8, count: 32)
        let legacy = PrekeyBundleStore(fileURL: fileURL)
        #expect(legacy.ingest(makeBundle(noiseKey: noiseKey, ids: [1, 2])))

        let relaunched = PrekeyBundleStore(fileURL: fileURL)
        #expect(!relaunched.hasUsableBundle(for: noiseKey))
        #expect(relaunched.assignPrekey(messageID: "m1", recipientNoiseKey: noiseKey) == nil)
    }

    private struct PrekeyStoreHarness {
        let dir: URL, fileURL: URL, suiteName: String, defaults: UserDefaults
        let notificationCenter = NotificationCenter()
        let locked = OSAllocatedUnfairLock(initialState: false)
        let currentTime = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))

        init() {
            let id = UUID().uuidString
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("prekey-bundle-store-tests-\(id)", isDirectory: true)
            fileURL = dir.appendingPathComponent("bundles.json")
            suiteName = "prekey-bundle-store-tests-\(id)"
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
        }

        func cleanup() {
            try? setPermissions(0o700)
            AppSupportFileStore.drainPendingWrites()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }

        func makeStore(maxPeers: Int = PrekeyBundleStore.Limits.maxPeers, lockable: Bool = false, isolatedObserver: Bool = false) -> PrekeyBundleStore {
            let clock = currentTime, lockFlag = locked
            let readData: (URL) throws -> Data = lockable
                ? { if lockFlag.withLock({ $0 }) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)) }; return try Data(contentsOf: $0) }
                : { try Data(contentsOf: $0) }
            return PrekeyBundleStore(
                fileURL: fileURL, maxPeers: maxPeers, now: { clock.withLock { $0 } },
                readData: readData, notificationCenter: isolatedObserver ? NotificationCenter() : notificationCenter, defaults: defaults
            )
        }

        func reload(_ maxPeers: Int = PrekeyBundleStore.Limits.maxPeers) -> PrekeyBundleStore { makeStore(maxPeers: maxPeers, isolatedObserver: true) }
        func key(_ byte: UInt8, first: UInt8? = nil) -> Data { var d = Data(repeating: byte, count: 32); if let first { d[0] = first }; return d }
        func pub() -> Data { Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation }
        func advance(_ seconds: TimeInterval) { currentTime.withLock { $0 = $0.addingTimeInterval(seconds) } }
        func setPermissions(_ posix: Int) throws { try FileManager.default.setAttributes([.posixPermissions: posix], ofItemAtPath: dir.path) }
        func setMode(_ mode: PrivacyMode, broadcast: Bool = true) {
            PrivacyModeSettings.setMode(mode, in: defaults, notificationCenter: broadcast ? notificationCenter : NotificationCenter())
        }
        func unlockAndPost() {
            locked.withLock { $0 = false }
            notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        }
        var fileExists: Bool { AppSupportFileStore.drainPendingWrites(); return FileManager.default.fileExists(atPath: fileURL.path) }

        func bundle(_ noiseKey: Data, ids: [UInt32] = [0, 1, 2], prekeys: [PrekeyBundle.Prekey]? = nil) -> PrekeyBundle {
            let nowMs = UInt64(currentTime.withLock { $0 }.timeIntervalSince1970 * 1000)
            let items = prekeys ?? ids.map { PrekeyBundle.Prekey(id: $0, publicKey: pub()) }
            return PrekeyBundle(noiseStaticPublicKey: noiseKey, prekeys: items, generatedAt: nowMs, signature: Data(count: PrekeyBundle.signatureLength))
        }

        @MainActor @discardableResult
        func seed(_ peer: Data, ids: [UInt32] = [1, 2], signing: Data, maxPeers: Int = PrekeyBundleStore.Limits.maxPeers) async throws -> Data {
            let store = reload(maxPeers)
            #expect(store.ingest(bundle(peer, ids: ids), signingPublicKey: signing))
            #expect(await waitForFile(exists: true))
            return try Data(contentsOf: fileURL)
        }

        @MainActor func waitForFile(exists: Bool) async -> Bool { await TestHelpers.waitUntil { fileExists == exists } }
        @MainActor func waitForFileChange(from previous: Data) async -> Bool {
            await TestHelpers.waitUntil { AppSupportFileStore.drainPendingWrites(); return (try? Data(contentsOf: fileURL)) != previous }
        }
    }

    @MainActor @Test func stealthLaunchScrubsLeftoverFileAndKeepsSessionBundlesInRamOnly() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let oldPeer = h.key(0xB9), ramPeer = h.key(0xBA), signing = h.key(0x12)
        try await h.seed(oldPeer, signing: signing)

        h.setMode(.stealth, broadcast: false)
        let store = h.makeStore()
        #expect(await h.waitForFile(exists: false))
        #expect(!store.hasUsableBundle(for: oldPeer))
        #expect(store.ingest(h.bundle(ramPeer, ids: [5, 6]), signingPublicKey: signing))
        #expect(store.assignPrekey(messageID: "s1", recipientNoiseKey: ramPeer)?.id == 5)
        #expect(store.assignPrekey(messageID: "s1", recipientNoiseKey: ramPeer)?.id == 5)
        #expect(store.assignPrekey(messageID: "s2", recipientNoiseKey: ramPeer)?.id == 6)
        #expect(!h.fileExists)
    }

    @MainActor @Test func disablingHistoryPersistenceScrubsDiskWhileKeepingRamSession() async {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peerA = h.key(0xBB), peerB = h.key(0xBC), signing = h.key(0x13)
        let store = h.makeStore()
        #expect(store.ingest(h.bundle(peerA, ids: [1, 2, 3]), signingPublicKey: signing))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: peerA)?.id == 1)
        #expect(await h.waitForFile(exists: true))

        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.notificationCenter)
        #expect(await h.waitForFile(exists: false))
        #expect(store.assignPrekey(messageID: "m2", recipientNoiseKey: peerA)?.id == 2)
        #expect(store.ingest(h.bundle(peerB, ids: [10]), signingPublicKey: signing))
        #expect(store.assignPrekey(messageID: "m3", recipientNoiseKey: peerB)?.id == 10)
        #expect(!h.fileExists)
        #expect(!h.reload().hasUsableBundle(for: peerA))
        #expect(!h.reload().hasUsableBundle(for: peerB))
    }

    @MainActor @Test func stealthToEverydayFlushesSessionBundlesToDisk() async {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peer = h.key(0xBD), signing = h.key(0x14)
        h.setMode(.stealth, broadcast: false)
        let store = h.makeStore()
        #expect(store.ingest(h.bundle(peer, ids: [1, 2]), signingPublicKey: signing))
        #expect(store.assignPrekey(messageID: "m1", recipientNoiseKey: peer)?.id == 1)
        #expect(!h.fileExists)

        h.setMode(.everyday)
        #expect(await h.waitForFile(exists: true))
        #expect(h.reload().assignPrekey(messageID: "m2", recipientNoiseKey: peer)?.id == 2)
    }

    @MainActor @Test func lockedBootToStealthClearsDeferredLoadAndRetriesBlockedScrub() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let oldPeer = h.key(0xC7), ramPeer = h.key(0xC8), signing = h.key(0x51)
        try await h.seed(oldPeer, signing: signing)

        h.locked.withLock { $0 = true }
        let store = h.makeStore(lockable: true)
        #expect(!store.hasUsableBundle(for: oldPeer))
        try h.setPermissions(0o555)
        h.setMode(.stealth)
        #expect(store.ingest(h.bundle(ramPeer, ids: [9]), signingPublicKey: signing))
        #expect(h.fileExists)

        try h.setPermissions(0o700)
        h.unlockAndPost()
        #expect(await h.waitForFile(exists: false))
        #expect(!store.hasUsableBundle(for: oldPeer))
        #expect(store.hasUsableBundle(for: ramPeer))
    }

    @MainActor @Test func pendingFileScrubRetriesOnUnlockAndDoesNotWipeEverydayWrites() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let stalePeer = h.key(0xCB), newPeer = h.key(0xCA), signing = h.key(0x53)
        try await h.seed(stalePeer, signing: signing)

        // Empty cache returns to Everyday while scrub is blocked -> unlock removes stale file.
        do {
            try h.setPermissions(0o555)
            h.setMode(.stealth, broadcast: false)
            let emptyStore = h.makeStore()
            #expect(!emptyStore.hasUsableBundle(for: stalePeer))
            h.setMode(.everyday)
            await TestHelpers.waitForMainQueueTurn()
            #expect(!emptyStore.hasUsableBundle(for: stalePeer))
            #expect(h.fileExists)
            try h.setPermissions(0o700)
            h.unlockAndPost()
            #expect(await h.waitForFile(exists: false))
        }

        // Failed scrub in Stealth with active bundle -> Everyday flush survives unlock notification.
        try await h.seed(stalePeer, signing: signing)
        try h.setPermissions(0o555)
        h.setMode(.stealth, broadcast: false)
        let activeStore = h.makeStore()
        #expect(activeStore.ingest(h.bundle(newPeer, ids: [4]), signingPublicKey: signing))
        try h.setPermissions(0o700)
        h.setMode(.everyday)
        #expect(await TestHelpers.waitUntil { h.fileExists && h.reload().hasUsableBundle(for: newPeer) })
        h.unlockAndPost()
        #expect(activeStore.hasUsableBundle(for: newPeer))
        #expect(h.fileExists)
        let reloaded = h.reload()
        #expect(reloaded.hasUsableBundle(for: newPeer))
        #expect(!reloaded.hasUsableBundle(for: stalePeer))
    }

    @MainActor @Test func wipeArmsPendingFileScrubAndDeletesFileOnUnlock() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peer = h.key(0xE3), signing = h.key(0x86)
        let store = h.makeStore()
        #expect(store.ingest(h.bundle(peer, ids: [1, 2]), signingPublicKey: signing))
        #expect(await h.waitForFile(exists: true))

        try h.setPermissions(0o555)
        store.wipe()
        #expect(!store.hasUsableBundle(for: peer))
        #expect(h.fileExists)

        try h.setPermissions(0o700)
        h.unlockAndPost()
        #expect(await h.waitForFile(exists: false))
        #expect(!h.reload().hasUsableBundle(for: peer))
    }

    @MainActor @Test func lockedBootInvalidatePurgesDurableBundleOnUnlock() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peerA = h.key(0xC5), peerB = h.key(0xC6)
        let seeder = h.reload()
        #expect(seeder.ingest(h.bundle(peerA, ids: [1, 2]), signingPublicKey: h.key(0x41)))
        #expect(seeder.ingest(h.bundle(peerB, ids: [3, 4]), signingPublicKey: h.key(0x43)))
        #expect(await h.waitForFile(exists: true))
        let durableBytes = try Data(contentsOf: h.fileURL)

        h.locked.withLock { $0 = true }
        let store = h.makeStore(lockable: true)
        store.invalidate(forNoiseKey: peerA, unlessSignedBy: h.key(0x42))
        h.unlockAndPost()
        #expect(await h.waitForFileChange(from: durableBytes))

        let reloaded = h.reload()
        #expect(!reloaded.hasUsableBundle(for: peerA))
        #expect(reloaded.hasUsableBundle(for: peerB))
    }

    @MainActor @Test func lockedBootMergePrefersFreshInMemoryOverFutureDatedDurable() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peer = h.key(0xD5), signing = h.key(0x66)
        let k0 = h.pub(), k1 = h.pub(), k2 = h.pub(), k3 = h.pub()
        let seeder = h.reload()
        #expect(seeder.ingest(h.bundle(peer, prekeys: [.init(id: 0, publicKey: k0), .init(id: 1, publicKey: k1)]), signingPublicKey: signing))
        #expect(seeder.assignPrekey(messageID: "before-step", recipientNoiseKey: peer)?.id == 0)
        #expect(await h.waitForFile(exists: true))
        let durableBytes = try Data(contentsOf: h.fileURL)

        h.advance(-(PrekeyBundleStore.Limits.maxFutureClockSkewSeconds + 120))
        h.locked.withLock { $0 = true }
        let store = h.makeStore(lockable: true)
        #expect(store.ingest(h.bundle(peer, prekeys: [.init(id: 0, publicKey: k0), .init(id: 2, publicKey: k2), .init(id: 3, publicKey: k3)]), signingPublicKey: signing))

        h.unlockAndPost()
        #expect(await h.waitForFileChange(from: durableBytes))
        #expect(store.assignPrekey(messageID: "after-unlock", recipientNoiseKey: peer)?.id == 2)
        #expect(h.reload().assignPrekey(messageID: "relaunch", recipientNoiseKey: peer)?.id == 3)
    }

    @MainActor @Test func lockedBootEvictionsStayPurgedAndReingestPreservesUsedIDs() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peerA = h.key(0xD6), peerB = h.key(0xD7), peerC = h.key(0xD8), sig = h.key(0x71)
        let k0 = h.pub(), k1 = h.pub()
        let bundleA = h.bundle(peerA, prekeys: [.init(id: 0, publicKey: k0), .init(id: 1, publicKey: k1)])
        let seeder = h.reload(2)
        #expect(seeder.ingest(bundleA, signingPublicKey: sig))
        #expect(seeder.assignPrekey(messageID: "used-0", recipientNoiseKey: peerA)?.id == 0)
        #expect(await h.waitForFile(exists: true))
        let durableBytes = try Data(contentsOf: h.fileURL)

        // Clock steps back so durable[peerA].updatedAt is newer; evict peerA then free a slot via invalidate.
        do {
            h.advance(-60)
            h.locked.withLock { $0 = true }
            let store = h.makeStore(maxPeers: 2, lockable: true)
            for (peer, id) in [(peerA, UInt32(0)), (peerB, 10), (peerC, 20)] {
                h.advance(1)
                #expect(store.ingest(peer == peerA ? bundleA : h.bundle(peer, ids: [id]), signingPublicKey: sig))
            }
            store.invalidate(forNoiseKey: peerC, unlessSignedBy: h.key(0x72))
            #expect(!store.hasUsableBundle(for: peerA))
            h.unlockAndPost()
            #expect(await h.waitForFileChange(from: durableBytes))
            #expect(!store.hasUsableBundle(for: peerA))
            #expect(store.hasUsableBundle(for: peerB))
            #expect(!h.reload(2).hasUsableBundle(for: peerA))
        }

        // Re-ingesting an evicted peer (even past overflow) preserves durable usedIDs while absent durable peers fail closed.
        let evicted = h.key(0xDF), live = h.key(0xE1), sig2 = h.key(0x81)
        let bundleLive = h.bundle(live, prekeys: [.init(id: 0, publicKey: k0), .init(id: 1, publicKey: k1)])
        seeder.wipe()
        #expect(seeder.ingest(h.bundle(evicted, ids: [1]), signingPublicKey: sig2))
        #expect(seeder.ingest(bundleLive, signingPublicKey: sig2))
        #expect(seeder.assignPrekey(messageID: "before-overflow", recipientNoiseKey: live)?.id == 0)
        #expect(await h.waitForFile(exists: true))
        let bytes2 = try Data(contentsOf: h.fileURL)

        h.locked.withLock { $0 = true }
        let store2 = h.makeStore(maxPeers: 2, lockable: true)
        #expect(store2.ingest(bundleLive, signingPublicKey: sig2))
        for idx in 0..<20 {
            h.advance(1)
            #expect(store2.ingest(h.bundle(h.key(0xF0, first: UInt8(idx)), ids: [UInt32(100 + idx)]), signingPublicKey: sig2))
        }
        h.advance(1)
        #expect(store2.ingest(bundleLive, signingPublicKey: sig2))
        store2.invalidate(forNoiseKey: h.key(0xF0, first: 19), unlessSignedBy: h.key(0x82))
        h.unlockAndPost()
        #expect(await h.waitForFileChange(from: bytes2))
        #expect(!store2.hasUsableBundle(for: evicted))
        #expect(store2.assignPrekey(messageID: "after-overflow", recipientNoiseKey: live)?.id == 1)
        #expect(!h.reload(2).hasUsableBundle(for: evicted))
    }

    @MainActor @Test func everydayRamOnlyPanicWipeDoesNotFlushBeforeWipe() async {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peer = h.key(0xEC), sig = h.key(0x91)
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: NotificationCenter())
        let store = h.makeStore()
        #expect(store.ingest(h.bundle(peer, ids: [1, 2]), signingPublicKey: sig))
        #expect(store.hasUsableBundle(for: peer))
        #expect(!h.fileExists)

        PrivacyModeSettings.resetForPanic(in: h.defaults, notificationCenter: h.notificationCenter)
        #expect(store.hasUsableBundle(for: peer))
        #expect(!h.fileExists)
        store.wipe()

        await TestHelpers.waitForMainQueueTurn()
        #expect(!store.hasUsableBundle(for: peer))
        #expect(!h.fileExists)
        #expect(!h.reload().hasUsableBundle(for: peer))
    }

    @MainActor @Test func lockedBootStealthBounceScrubsAndNeverResurrectsDurable() async throws {
        let h = PrekeyStoreHarness()
        defer { h.cleanup() }
        let peer = h.key(0xC9), sig = h.key(0x55)
        try await h.seed(peer, signing: sig)
        h.locked.withLock { $0 = true }
        let store = h.makeStore(lockable: true)
        #expect(!store.hasUsableBundle(for: peer))
        try h.setPermissions(0o555)
        h.setMode(.stealth)
        h.setMode(.everyday)
        await TestHelpers.waitForMainQueueTurn()
        #expect(!store.hasUsableBundle(for: peer))
        #expect(h.fileExists)
        try h.setPermissions(0o700)
        h.unlockAndPost()
        #expect(await h.waitForFile(exists: false))
        #expect(!store.hasUsableBundle(for: peer))
        #expect(!h.reload().hasUsableBundle(for: peer))
    }
}

/// Envelope v2 wire compatibility: the prekey ID rides an optional TLV that
/// v1 decoders skip as unknown.
struct CourierEnvelopeV2Tests {

    @Test func prekeyIDRoundTrips() throws {
        let envelope = CourierEnvelope(
            recipientTag: Data(repeating: 0x11, count: CourierEnvelope.tagLength),
            expiry: UInt64(Date().timeIntervalSince1970 * 1000) + 60_000,
            ciphertext: Data("ciphertext".utf8),
            copies: 4,
            prekeyID: 0xAABB_CCDD
        )
        let encoded = try #require(envelope.encode())
        let decoded = try #require(CourierEnvelope.decode(encoded))
        #expect(decoded == envelope)
        #expect(decoded.prekeyID == 0xAABB_CCDD)
    }

    @Test func v1EnvelopeDecodesWithNilPrekeyID() throws {
        let envelope = CourierEnvelope(
            recipientTag: Data(repeating: 0x22, count: CourierEnvelope.tagLength),
            expiry: UInt64(Date().timeIntervalSince1970 * 1000) + 60_000,
            ciphertext: Data("legacy".utf8)
        )
        let encoded = try #require(envelope.encode())
        let decoded = try #require(CourierEnvelope.decode(encoded))
        #expect(decoded.prekeyID == nil)
    }

    @Test func v1EncodingIsByteIdenticalWithoutPrekeyID() throws {
        // Static-sealed envelopes must stay on the pre-prekey wire format.
        let tag = Data(repeating: 0x33, count: CourierEnvelope.tagLength)
        let expiry: UInt64 = 1_800_000_000_000
        let ciphertext = Data("same".utf8)
        let v1 = try #require(CourierEnvelope(recipientTag: tag, expiry: expiry, ciphertext: ciphertext).encode())
        let v1Explicit = try #require(CourierEnvelope(recipientTag: tag, expiry: expiry, ciphertext: ciphertext, prekeyID: nil).encode())
        #expect(v1 == v1Explicit)
        // And a v2 envelope is the v1 bytes plus one trailing TLV a v1
        // decoder skips as unknown.
        let v2 = try #require(CourierEnvelope(recipientTag: tag, expiry: expiry, ciphertext: ciphertext, prekeyID: 7).encode())
        #expect(v2.prefix(v1.count) == v1)
        #expect(v2.count == v1.count + 3 + 4)
    }

    @Test func withCopiesPreservesPrekeyID() {
        let envelope = CourierEnvelope(
            recipientTag: Data(repeating: 0x44, count: CourierEnvelope.tagLength),
            expiry: 1,
            ciphertext: Data([0x01]),
            copies: 4,
            prekeyID: 9
        )
        #expect(envelope.withCopies(2).prekeyID == 9)
    }
}
