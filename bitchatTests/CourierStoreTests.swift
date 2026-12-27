//
// CourierStoreTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
import os
import BitFoundation
@testable import bitchat

struct CourierStoreTests {

    private static let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

    private func makeStore(now: Date = baseDate) -> CourierStore {
        CourierStore(persistsToDisk: false, now: { now })
    }

    /// Store whose clock can be advanced by tests.
    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func makeEnvelope(
        recipientKey: Data = Data(repeating: 0xB0, count: 32),
        sealedAt: Date = baseDate,
        lifetime: TimeInterval = 60 * 60,
        ciphertext: Data = Data((0..<96).map { _ in UInt8.random(in: 0...255) })
    ) -> CourierEnvelope {
        CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: recipientKey,
                epochDay: CourierEnvelope.epochDay(for: sealedAt)
            ),
            expiry: UInt64((sealedAt.timeIntervalSince1970 + lifetime) * 1000),
            ciphertext: ciphertext
        )
    }

    private let depositorA = Data(repeating: 0xA1, count: 32)
    private let depositorB = Data(repeating: 0xA2, count: 32)

    // MARK: - Deposit and handover

    @Test func depositThenTakeForRecipient() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey)

        #expect(store.deposit(envelope, from: depositorA))
        let taken = store.takeEnvelopes(for: recipientKey)
        #expect(taken == [envelope])
        // Handover removes the envelope.
        #expect(store.takeEnvelopes(for: recipientKey).isEmpty)
    }

    @Test func takeIgnoresOtherRecipients() {
        let store = makeStore()
        let envelope = makeEnvelope(recipientKey: Data(repeating: 0xB0, count: 32))
        store.deposit(envelope, from: depositorA)
        #expect(store.takeEnvelopes(for: Data(repeating: 0xCC, count: 32)).isEmpty)
        #expect(store.takeEnvelopes(for: Data(repeating: 0xB0, count: 32)).count == 1)
    }

    @Test func rejectedPhysicalHandoverRetainsEnvelopeUntilAcceptedRetry() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey)
        #expect(store.deposit(envelope, from: depositorA))

        var rejectedOffers: [CourierEnvelope] = []
        let rejected = store.handoverEnvelopes(for: recipientKey) { offered in
            rejectedOffers.append(offered)
            return false
        }

        #expect(rejected == 0)
        #expect(rejectedOffers == [envelope])
        #expect(!store.isEmpty)

        var acceptedOffers: [CourierEnvelope] = []
        let accepted = store.handoverEnvelopes(for: recipientKey) { offered in
            acceptedOffers.append(offered)
            return true
        }
        #expect(accepted == 1)
        #expect(acceptedOffers == [envelope])
        #expect(store.isEmpty)
    }

    @Test func midTrainFragmentRejectionRetainsDurableEnvelope() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey)
        #expect(store.deposit(envelope, from: depositorA))

        var attemptedFragments: [Int] = []
        let accepted = store.handoverEnvelopes(for: recipientKey) { _ in
            [0, 1, 2].allSatisfy { fragment in
                attemptedFragments.append(fragment)
                return fragment != 1
            }
        }

        #expect(accepted == 0)
        #expect(attemptedFragments == [0, 1])
        #expect(!store.isEmpty)
        #expect(store.takeEnvelopes(for: recipientKey) == [envelope])
    }

    @Test func duplicateDepositIsIdempotent() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey)
        #expect(store.deposit(envelope, from: depositorA))
        #expect(store.deposit(envelope, from: depositorA))
        #expect(store.takeEnvelopes(for: recipientKey).count == 1)
    }

    // MARK: - Validity

    @Test func rejectsExpiredAndOversizedAndMalformed() {
        let store = makeStore()
        let expired = makeEnvelope(sealedAt: Self.baseDate.addingTimeInterval(-7200), lifetime: 3600)
        #expect(!store.deposit(expired, from: depositorA))

        let oversized = makeEnvelope(ciphertext: Data(repeating: 0, count: CourierEnvelope.maxCiphertextBytes + 1))
        #expect(!store.deposit(oversized, from: depositorA))

        let badTag = CourierEnvelope(
            recipientTag: Data(repeating: 0, count: 4),
            expiry: UInt64((Self.baseDate.timeIntervalSince1970 + 3600) * 1000),
            ciphertext: Data(repeating: 1, count: 16)
        )
        #expect(!store.deposit(badTag, from: depositorA))
    }

    @Test func rejectsExpiryBeyondPolicyLifetime() {
        let store = makeStore()
        let pinned = makeEnvelope(lifetime: 7 * 24 * 60 * 60)
        #expect(!store.deposit(pinned, from: depositorA))
    }

    // MARK: - Quotas

    @Test func perDepositorQuota() {
        let store = makeStore()
        for _ in 0..<CourierStore.Limits.maxPerFavoriteDepositor {
            #expect(store.deposit(makeEnvelope(), from: depositorA))
        }
        #expect(!store.deposit(makeEnvelope(), from: depositorA))
        // A different depositor still has room.
        #expect(store.deposit(makeEnvelope(), from: depositorB))
    }

    @Test func totalQuotaEvictsOldestFirst() {
        let store = makeStore()
        let firstRecipient = Data(repeating: 0xD0, count: 32)
        let first = makeEnvelope(recipientKey: firstRecipient)
        store.deposit(first, from: depositorA)

        // Fill to the cap using distinct depositors to dodge the per-depositor quota.
        var deposited = 1
        var depositorByte: UInt8 = 1
        while deposited < CourierStore.Limits.maxEnvelopes + 1 {
            let depositor = Data(repeating: depositorByte, count: 32)
            for _ in 0..<CourierStore.Limits.maxPerFavoriteDepositor where deposited < CourierStore.Limits.maxEnvelopes + 1 {
                #expect(store.deposit(makeEnvelope(), from: depositor))
                deposited += 1
            }
            depositorByte += 1
        }

        // The first envelope was evicted to make room.
        #expect(store.takeEnvelopes(for: firstRecipient).isEmpty)
    }

    // MARK: - Expiry over time

    @Test func expiredEnvelopesAreNotHandedOver() {
        let clock = Clock(Self.baseDate)
        let store = CourierStore(persistsToDisk: false, now: { clock.now })
        let recipientKey = Data(repeating: 0xB0, count: 32)
        store.deposit(makeEnvelope(recipientKey: recipientKey, lifetime: 3600), from: depositorA)

        clock.now = Self.baseDate.addingTimeInterval(7200)
        #expect(store.takeEnvelopes(for: recipientKey).isEmpty)
    }

    // MARK: - Panic wipe

    @Test func wipeDropsEverything() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        store.deposit(makeEnvelope(recipientKey: recipientKey), from: depositorA)
        store.wipe()
        #expect(store.takeEnvelopes(for: recipientKey).isEmpty)
    }

    // MARK: - Persistence

    private struct DiskStoreHarness {
        let rootDir: URL
        let fileURL: URL
        let defaults: UserDefaults
        let suiteName: String
        let notificationCenter = NotificationCenter()
        let locked = OSAllocatedUnfairLock(initialState: false)

        init(nestedSubdirectory: String? = nil) {
            let id = UUID().uuidString
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("courier-store-tests-\(id)", isDirectory: true)
            let parent = nestedSubdirectory.map { root.appendingPathComponent($0, isDirectory: true) } ?? root
            rootDir = root
            fileURL = parent.appendingPathComponent("envelopes.json")
            suiteName = "courier-store-tests-\(id)"
            defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
        }

        var fileExists: Bool {
            AppSupportFileStore.drainPendingWrites()
            return FileManager.default.fileExists(atPath: fileURL.path)
        }

        func enterStealth(notify: Bool = true) {
            // setMode(.stealth) also purges the process-wide read receipt queue.
            defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
            PrivacyModeSettings.setPersistPrivateHistory(
                false, in: defaults, notificationCenter: notify ? notificationCenter : NotificationCenter()
            )
        }

        func makeStore(
            now: @escaping () -> Date = { CourierStoreTests.baseDate },
            lockable: Bool = false,
            isolatedObserver: Bool = false
        ) -> CourierStore {
            let lockFlag = locked
            let readData: (URL) throws -> Data = lockable
                ? { url in
                    if lockFlag.withLock({ $0 }) {
                        throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                    }
                    return try Data(contentsOf: url)
                }
                : { try Data(contentsOf: $0) }
            return CourierStore(
                persistsToDisk: true,
                fileURL: fileURL,
                now: now,
                readData: readData,
                notificationCenter: isolatedObserver ? NotificationCenter() : notificationCenter,
                defaults: defaults
            )
        }

        @MainActor func waitForFile(exists: Bool) async -> Bool {
            await TestHelpers.waitUntil { fileExists == exists }
        }

        func cleanup() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDir.path)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootDir)
        }
    }

    @Test func persistsAndReloadsAcrossInstances() throws {
        // Isolated on-disk location so the test never touches the real store.
        let harness = DiskStoreHarness()
        defer { harness.cleanup() }

        let first = harness.makeStore()
        let recipientKey = Data(repeating: 0xE0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey)
        #expect(first.deposit(envelope, from: depositorA))

        let second = harness.makeStore(isolatedObserver: true)
        #expect(second.takeEnvelopes(for: recipientKey) == [envelope])
    }

    @MainActor @Test func protectedDataReadFailureDoesNotOverwriteDurableMailAndMergesOnRecovery() async {
        let harness = DiskStoreHarness()
        defer { harness.cleanup() }

        let durableRecipient = Data(repeating: 0xE1, count: 32)
        let wakeRecipient = Data(repeating: 0xE2, count: 32)
        let durableEnvelope = makeEnvelope(recipientKey: durableRecipient)
        let wakeEnvelope = makeEnvelope(recipientKey: wakeRecipient)
        let seed = harness.makeStore(isolatedObserver: true)
        #expect(seed.deposit(durableEnvelope, from: depositorA))
        #expect(await harness.waitForFile(exists: true))
        let durableBytes = try? Data(contentsOf: harness.fileURL)

        harness.locked.withLock { $0 = true }
        let restored = harness.makeStore(lockable: true)
        #expect(restored.deposit(wakeEnvelope, from: depositorB))

        // The locked wake accepted new work in memory but did not replace the
        // unreadable file with that partial view.
        AppSupportFileStore.drainPendingWrites()
        #expect((try? Data(contentsOf: harness.fileURL)) == durableBytes)

        harness.locked.withLock { $0 = false }
        harness.notificationCenter.post(
            name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
            object: nil
        )
        #expect(await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return (try? Data(contentsOf: harness.fileURL)) != durableBytes
        })

        let afterUnlock = harness.makeStore(isolatedObserver: true)
        #expect(afterUnlock.takeEnvelopes(for: durableRecipient) == [durableEnvelope])
        #expect(afterUnlock.takeEnvelopes(for: wakeRecipient) == [wakeEnvelope])
    }

    // MARK: - Tiers (open couriering)

    @Test func verifiedTierGetsSmallerPerDepositorQuota() {
        let store = makeStore()
        for _ in 0..<CourierStore.Limits.maxPerVerifiedDepositor {
            #expect(store.deposit(makeEnvelope(), from: depositorA, tier: .verified))
        }
        #expect(!store.deposit(makeEnvelope(), from: depositorA, tier: .verified))
        // The same depositor promoted to favorite gets the larger quota.
        #expect(store.deposit(makeEnvelope(), from: depositorB, tier: .favorite))
    }

    @Test func verifiedPoolIsCappedIndependentlyOfFavorites() {
        let store = makeStore()
        var depositorByte: UInt8 = 1
        var accepted = 0
        while accepted < CourierStore.Limits.maxVerifiedEnvelopes {
            let depositor = Data(repeating: depositorByte, count: 32)
            for _ in 0..<CourierStore.Limits.maxPerVerifiedDepositor where accepted < CourierStore.Limits.maxVerifiedEnvelopes {
                #expect(store.deposit(makeEnvelope(), from: depositor, tier: .verified))
                accepted += 1
            }
            depositorByte += 1
        }
        // Verified pool full: another verified deposit is rejected...
        #expect(!store.deposit(makeEnvelope(), from: Data(repeating: 0xEE, count: 32), tier: .verified))
        // ...but favorites still have their share.
        #expect(store.deposit(makeEnvelope(), from: depositorA, tier: .favorite))
    }

    @Test func overflowEvictsVerifiedTierBeforeFavorites() {
        let store = makeStore()
        let favoriteRecipient = Data(repeating: 0xD0, count: 32)
        let verifiedRecipient = Data(repeating: 0xD1, count: 32)
        // Oldest envelope is a favorite deposit; a verified one follows.
        #expect(store.deposit(makeEnvelope(recipientKey: favoriteRecipient), from: depositorA, tier: .favorite))
        #expect(store.deposit(makeEnvelope(recipientKey: verifiedRecipient), from: depositorB, tier: .verified))

        // Fill to the total cap with favorite deposits from distinct depositors.
        var depositorByte: UInt8 = 10
        var count = 2
        while count < CourierStore.Limits.maxEnvelopes {
            let depositor = Data(repeating: depositorByte, count: 32)
            for _ in 0..<CourierStore.Limits.maxPerFavoriteDepositor where count < CourierStore.Limits.maxEnvelopes {
                #expect(store.deposit(makeEnvelope(), from: depositor, tier: .favorite))
                count += 1
            }
            depositorByte += 1
        }

        // The next favorite deposit evicts the verified envelope, not the
        // older favorite one.
        #expect(store.deposit(makeEnvelope(), from: Data(repeating: 0xEF, count: 32), tier: .favorite))
        #expect(store.takeEnvelopes(for: verifiedRecipient).isEmpty)
        #expect(store.takeEnvelopes(for: favoriteRecipient).count == 1)
    }

    @Test func verifiedDepositIsRejectedWhenStoreIsFullOfFavorites() {
        let store = makeStore()
        var depositorByte: UInt8 = 10
        var count = 0
        while count < CourierStore.Limits.maxEnvelopes {
            let depositor = Data(repeating: depositorByte, count: 32)
            for _ in 0..<CourierStore.Limits.maxPerFavoriteDepositor where count < CourierStore.Limits.maxEnvelopes {
                #expect(store.deposit(makeEnvelope(), from: depositor, tier: .favorite))
                count += 1
            }
            depositorByte += 1
        }
        // A verified deposit must not displace favorite-tier mail.
        #expect(!store.deposit(makeEnvelope(), from: Data(repeating: 0xEE, count: 32), tier: .verified))
        // A favorite deposit still can (oldest-favorite eviction).
        #expect(store.deposit(makeEnvelope(), from: Data(repeating: 0xEF, count: 32), tier: .favorite))
    }

    // MARK: - Spray-and-wait

    @Test func sprayHalvesBudgetAndSkipsIneligibleCouriers() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey).withCopies(4)
        #expect(store.deposit(envelope, from: depositorA))

        // The recipient themselves never gets a spray copy (handover path).
        #expect(store.takeSprayCopies(for: recipientKey).isEmpty)
        // Neither does the depositor.
        #expect(store.takeSprayCopies(for: depositorA).isEmpty)

        // A fresh courier gets half the budget.
        let courierX = Data(repeating: 0xC1, count: 32)
        let sprayedToX = store.takeSprayCopies(for: courierX)
        #expect(sprayedToX.count == 1)
        #expect(sprayedToX.first?.copies == 2)
        // Same courier again: no double spend.
        #expect(store.takeSprayCopies(for: courierX).isEmpty)

        // Next courier gets half the remainder (2 -> give 1, keep 1).
        let courierY = Data(repeating: 0xC2, count: 32)
        let sprayedToY = store.takeSprayCopies(for: courierY)
        #expect(sprayedToY.count == 1)
        #expect(sprayedToY.first?.copies == 1)

        // Budget exhausted (carry-only): nothing left to spray.
        #expect(store.takeSprayCopies(for: Data(repeating: 0xC3, count: 32)).isEmpty)
        // The carried original is still deliverable.
        #expect(store.takeEnvelopes(for: recipientKey).count == 1)
    }

    @Test func rejectedSprayTransferPreservesBudgetAndCourierEligibility() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let courier = Data(repeating: 0xC1, count: 32)
        #expect(store.deposit(makeEnvelope(recipientKey: recipientKey).withCopies(4), from: depositorA))

        var rejectedOffers: [CourierEnvelope] = []
        let rejected = store.transferSprayCopies(to: courier) { offered in
            rejectedOffers.append(offered)
            return false
        }

        #expect(rejected == 0)
        #expect(rejectedOffers.map(\.copies) == [2])

        // The same courier remains eligible and receives the original half
        // budget, proving neither `copies` nor `sprayedTo` changed on failure.
        let acceptedRetry = store.takeSprayCopies(for: courier)
        #expect(acceptedRetry.map(\.copies) == [2])
        let nextCourier = store.takeSprayCopies(for: Data(repeating: 0xC2, count: 32))
        #expect(nextCourier.map(\.copies) == [1])
    }

    @Test func carryOnlyEnvelopesAreNeverSprayed() {
        let store = makeStore()
        #expect(store.deposit(makeEnvelope(), from: depositorA))
        #expect(store.takeSprayCopies(for: Data(repeating: 0xC1, count: 32)).isEmpty)
    }

    @Test func duplicateDepositKeepsLargerSprayBudget() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let ciphertext = Data(repeating: 0x42, count: 96)
        let carryOnly = makeEnvelope(recipientKey: recipientKey, ciphertext: ciphertext)
        #expect(store.deposit(carryOnly, from: depositorA))
        #expect(store.deposit(carryOnly.withCopies(4), from: depositorB))

        let sprayed = store.takeSprayCopies(for: Data(repeating: 0xC1, count: 32))
        #expect(sprayed.first?.copies == 2)
    }

    @Test func duplicateReplayCannotReplenishSpentSprayBudget() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let original = makeEnvelope(recipientKey: recipientKey).withCopies(8)
        #expect(store.deposit(original, from: depositorA))

        let courierX = Data(repeating: 0xC1, count: 32)
        let courierY = Data(repeating: 0xC2, count: 32)
        let courierZ = Data(repeating: 0xC3, count: 32)
        let courierW = Data(repeating: 0xC4, count: 32)
        #expect(store.takeSprayCopies(for: courierX).map(\.copies) == [4])

        // Replaying the original signed deposit still accepts idempotently,
        // but it cannot reset the local branch from 4 copies back to 8.
        #expect(store.deposit(original, from: depositorA))
        #expect(store.takeSprayCopies(for: courierY).map(\.copies) == [2])
        #expect(store.deposit(original, from: depositorA))
        #expect(store.takeSprayCopies(for: courierZ).map(\.copies) == [1])
        #expect(store.deposit(original, from: depositorA))
        #expect(store.takeSprayCopies(for: courierW).isEmpty)
    }

    // MARK: - Remote handover (relayed announces)

    @Test func remoteHandoverIsNonDestructiveAndCooledDown() {
        let store = makeStore()
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey).withCopies(4)
        #expect(store.deposit(envelope, from: depositorA))

        let first = store.envelopesForRemoteHandover(recipientNoiseKey: recipientKey, cooldown: 600)
        #expect(first.count == 1)
        // The flooded copy carries no spray budget.
        #expect(first.first?.copies == 1)
        // Non-destructive: the envelope is still carried...
        #expect(!store.isEmpty)
        // ...and inside the cooldown it is not re-flooded.
        #expect(store.envelopesForRemoteHandover(recipientNoiseKey: recipientKey, cooldown: 600).isEmpty)
        // A direct encounter still hands it over destructively.
        #expect(store.takeEnvelopes(for: recipientKey).count == 1)
        #expect(store.isEmpty)
    }

    // MARK: - Legacy persistence

    @Test func legacyPersistedFileLoadsAsFavoriteCarryOnly() throws {
        let harness = DiskStoreHarness()
        defer { harness.cleanup() }
        try FileManager.default.createDirectory(at: harness.rootDir, withIntermediateDirectories: true)

        // Envelope persisted by a pre-tier/pre-spray build: no tier, copies,
        // or spray bookkeeping fields.
        let recipientKey = Data(repeating: 0xB0, count: 32)
        let envelope = makeEnvelope(recipientKey: recipientKey)
        let legacy: [[String: Any]] = [[
            "recipientTag": envelope.recipientTag.base64EncodedString(),
            "expiry": envelope.expiry,
            "ciphertext": envelope.ciphertext.base64EncodedString(),
            "depositorNoiseKey": depositorA.base64EncodedString(),
            "storedAt": Self.baseDate.timeIntervalSinceReferenceDate
        ]]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        try data.write(to: harness.fileURL)

        let store = harness.makeStore()
        // Carry-only, so never sprayed...
        #expect(store.takeSprayCopies(for: Data(repeating: 0xC1, count: 32)).isEmpty)
        // ...but still delivered on encounter.
        #expect(store.takeEnvelopes(for: recipientKey).count == 1)
    }

    // MARK: - Stealth and RAM-only persistence

    @MainActor @Test func switchingToStealthScrubsDiskAndKeepsSessionMail() async {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        let recipientA = Data(repeating: 0xE5, count: 32), recipientB = Data(repeating: 0xE6, count: 32)
        let envelopeA = makeEnvelope(recipientKey: recipientA), envelopeB = makeEnvelope(recipientKey: recipientB)
        let store = h.makeStore()
        #expect(store.deposit(envelopeA, from: depositorA))
        #expect(await h.waitForFile(exists: true))

        h.enterStealth()
        #expect(await h.waitForFile(exists: false))
        #expect(store.deposit(envelopeB, from: depositorB))
        #expect(!h.fileExists)
        #expect(store.takeEnvelopes(for: recipientA) == [envelopeA])
        #expect(store.takeEnvelopes(for: recipientB) == [envelopeB])
    }

    @MainActor @Test func stealthAndRamOnlyLaunchScrubLeftoverFileAndStayOffDisk() async {
        let h = DiskStoreHarness(nestedSubdirectory: "courier")
        defer { h.cleanup() }
        let oldRecipient = Data(repeating: 0xE7, count: 32), ramRecipient = Data(repeating: 0xE8, count: 32)

        for applyNonPersisting in [
            { h.enterStealth(notify: false) },
            {
                PrivacyModeSettings.setMode(.everyday, in: h.defaults, notificationCenter: NotificationCenter())
                PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: NotificationCenter())
            }
        ] {
            PrivacyModeSettings.setMode(.everyday, in: h.defaults, notificationCenter: NotificationCenter())
            #expect(h.makeStore(isolatedObserver: true).deposit(makeEnvelope(recipientKey: oldRecipient), from: depositorA))
            #expect(await h.waitForFile(exists: true))

            applyNonPersisting()
            let ramEnvelope = makeEnvelope(recipientKey: ramRecipient).withCopies(4)
            let store = h.makeStore()
            #expect(store.isEmpty)
            #expect(!h.fileExists)
            #expect(store.deposit(ramEnvelope, from: depositorB))
            #expect(store.envelopesForRemoteHandover(recipientNoiseKey: ramRecipient, cooldown: 600).count == 1)
            store.markBridgePublished(ramEnvelope)
            #expect(store.takeSprayCopies(for: Data(repeating: 0xC5, count: 32)).count == 1)
            #expect(!h.fileExists)
            #expect(store.takeEnvelopes(for: ramRecipient).count == 1)
        }

        try? FileManager.default.removeItem(at: h.rootDir)
        h.enterStealth(notify: false)
        #expect(h.makeStore().deposit(makeEnvelope(recipientKey: ramRecipient), from: depositorA))
        #expect(!FileManager.default.fileExists(atPath: h.fileURL.deletingLastPathComponent().path))
    }

    @MainActor @Test func togglingHistoryPersistenceScrubsDiskAndFlushesUnexpiredSessionMail() async throws {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        let clock = Clock(Self.baseDate)
        let shortRecipient = Data(repeating: 0xE9, count: 32), longRecipient = Data(repeating: 0xEA, count: 32)
        let store = h.makeStore(now: { clock.now })
        let shortLived = makeEnvelope(recipientKey: shortRecipient, lifetime: 600)
        #expect(store.deposit(shortLived, from: depositorA))
        #expect(await h.waitForFile(exists: true))

        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: h.notificationCenter)
        #expect(await h.waitForFile(exists: false))

        let longLived = makeEnvelope(recipientKey: longRecipient, lifetime: 7200)
        #expect(store.deposit(longLived, from: depositorB))
        #expect(await TestHelpers.waitUntil { store.carriedCount == 2 })
        #expect(!h.fileExists)

        clock.now = Self.baseDate.addingTimeInterval(1200)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: h.defaults, notificationCenter: h.notificationCenter)
        #expect(await h.waitForFile(exists: true))

        let persisted = try JSONDecoder().decode([CourierStore.StoredEnvelope].self, from: Data(contentsOf: h.fileURL))
        #expect(persisted.map(\.envelope) == [longLived])

        let reloaded = h.makeStore(now: { clock.now }, isolatedObserver: true)
        #expect(reloaded.takeEnvelopes(for: shortRecipient).isEmpty)
        #expect(reloaded.takeEnvelopes(for: longRecipient) == [longLived])
    }

    @MainActor @Test func markBridgePublishedBeforeDeferredObserverPrunesExpiredMail() async throws {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        let clock = Clock(Self.baseDate)
        let shortRecipient = Data(repeating: 0xEE, count: 32), longRecipient = Data(repeating: 0xEF, count: 32)
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: NotificationCenter())
        let store = h.makeStore(now: { clock.now })
        let shortLived = makeEnvelope(recipientKey: shortRecipient, lifetime: 600)
        let longLived = makeEnvelope(recipientKey: longRecipient, lifetime: 7200)
        #expect(store.deposit(shortLived, from: depositorA))
        #expect(store.deposit(longLived, from: depositorB))
        #expect(!h.fileExists)

        clock.now = Self.baseDate.addingTimeInterval(1200)
        // Re-enable persistence on MainActor and write before the deferred observer runs.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: h.defaults, notificationCenter: h.notificationCenter)
        store.markBridgePublished(longLived)
        #expect(await h.waitForFile(exists: true))

        let persisted = try JSONDecoder().decode([CourierStore.StoredEnvelope].self, from: Data(contentsOf: h.fileURL))
        #expect(persisted.map(\.envelope) == [longLived])
        #expect(persisted.first?.lastBridgePublishAt == clock.now)
        #expect(await TestHelpers.waitUntil { store.carriedCount == 1 })
    }

    @MainActor @Test func everydayRamOnlyPanicWipeDoesNotFlushBeforeWipe() async {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        PrivacyModeSettings.setPersistPrivateHistory(false, in: h.defaults, notificationCenter: NotificationCenter())
        let store = h.makeStore()
        #expect(store.deposit(makeEnvelope(recipientKey: Data(repeating: 0xEB, count: 32)), from: depositorA))
        #expect(!h.fileExists)

        // Matches ChatViewModel+PanicWipe ordering: resetForPanic runs before wipe().
        PrivacyModeSettings.resetForPanic(in: h.defaults, notificationCenter: h.notificationCenter)
        #expect(!h.fileExists)
        store.wipe()

        await TestHelpers.waitForMainQueueTurn()
        #expect(store.isEmpty)
        #expect(!h.fileExists)
    }

    @MainActor @Test func lockedBootStealthBounceClearsDeferredLoadAndRetriesBlockedScrubOnUnlock() async throws {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        let staleRecipient = Data(repeating: 0xEC, count: 32)
        #expect(h.makeStore(isolatedObserver: true).deposit(makeEnvelope(recipientKey: staleRecipient), from: depositorA))
        #expect(await h.waitForFile(exists: true))

        h.locked.withLock { $0 = true }
        let store = h.makeStore(lockable: true)
        #expect(store.isEmpty)

        // Block unlink while bouncing Everyday -> Stealth -> Everyday before unlock.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.rootDir.path)
        h.enterStealth()
        PrivacyModeSettings.setMode(.everyday, in: h.defaults, notificationCenter: h.notificationCenter)
        await TestHelpers.waitForMainQueueTurn()
        #expect(store.isEmpty)
        #expect(h.fileExists)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: h.rootDir.path)
        h.locked.withLock { $0 = false }
        h.notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(await h.waitForFile(exists: false))
        #expect(store.isEmpty)
    }

    @MainActor @Test func wipeForPanicVerifiedReportsRemovalFailureAndSuccess() async throws {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        let store = h.makeStore()
        #expect(store.wipeForPanicVerified())

        #expect(store.deposit(makeEnvelope(recipientKey: Data(repeating: 0xED, count: 32)), from: depositorA))
        #expect(await h.waitForFile(exists: true))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.rootDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: h.rootDir.path) }
        #expect(!store.wipeForPanicVerified())
        #expect(store.isEmpty)
        #expect(h.fileExists)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: h.rootDir.path)
        #expect(store.wipeForPanicVerified())
        #expect(!h.fileExists)
    }

    @MainActor @Test func retryAfterFailedScrubAndFailedSavePrunesExpiredMail() async throws {
        let h = DiskStoreHarness()
        defer { h.cleanup() }
        let clock = Clock(Self.baseDate)
        let shortRecipient = Data(repeating: 0xF0, count: 32), longRecipient = Data(repeating: 0xF1, count: 32)
        let store = h.makeStore(now: { clock.now })
        let shortLived = makeEnvelope(recipientKey: shortRecipient, lifetime: 600)
        let longLived = makeEnvelope(recipientKey: longRecipient, lifetime: 7200)
        #expect(store.deposit(shortLived, from: depositorA))
        #expect(store.deposit(longLived, from: depositorB))
        #expect(await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            let saved = try? JSONDecoder().decode([CourierStore.StoredEnvelope].self, from: Data(contentsOf: h.fileURL))
            return saved?.count == 2
        })

        // Fail both the Stealth scrub and the re-enabled Everyday save.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.rootDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: h.rootDir.path) }
        h.enterStealth()
        _ = store.isEmpty
        PrivacyModeSettings.setMode(.everyday, in: h.defaults, notificationCenter: h.notificationCenter)
        await TestHelpers.waitForMainQueueTurn()
        _ = store.isEmpty

        // Expire short-lived mail before write access returns and the retry runs.
        clock.now = Self.baseDate.addingTimeInterval(1200)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.rootDir.path)
        h.notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        _ = store.isEmpty
        AppSupportFileStore.drainPendingWrites()

        let persisted = try JSONDecoder().decode([CourierStore.StoredEnvelope].self, from: Data(contentsOf: h.fileURL))
        #expect(persisted.map(\.envelope) == [longLived])
        #expect(await TestHelpers.waitUntil { store.carriedCount == 1 })
    }
}
