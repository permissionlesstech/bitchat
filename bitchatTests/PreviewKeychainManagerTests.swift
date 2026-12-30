import Foundation
import Security
import Testing
import BitFoundation
@testable import bitchat

@Suite("PreviewKeychainManager Tests")
struct PreviewKeychainManagerTests {

    @Test("Install lifecycle distinguishes upgrade, reinstall, bootstrap, and unreadable keychain")
    func installLifecycleDecision() {
        #expect(KeychainManager.installLifecycleAction(
            containerKnowsMarker: true,
            markerRead: .success(Data([1]))
        ) == .markerPresent)
        #expect(KeychainManager.installLifecycleAction(
            containerKnowsMarker: false,
            markerRead: .success(Data([1]))
        ) == .clearStaleKeys)
        #expect(KeychainManager.installLifecycleAction(
            containerKnowsMarker: false,
            markerRead: .itemNotFound
        ) == .bootstrapMarker)
        #expect(KeychainManager.installLifecycleAction(
            containerKnowsMarker: false,
            markerRead: .deviceLocked
        ) == .retryLater)
        #expect(KeychainManager.installLifecycleAction(
            containerKnowsMarker: false,
            cleanupPending: true,
            markerRead: .itemNotFound
        ) == .clearStaleKeys)
    }

    @Test("An unlock between the two marker reads does not look like a reinstall")
    func unlockBetweenMarkerReadsKeepsEstablishedInstall() {
        let phone = EstablishedInstall(locked: true)
        phone.unlocksAfterNextRead = true

        let duringUnlock = phone.evaluate()
        #expect(duringUnlock.action == .retryLater)
        #expect(duringUnlock.containerKnowsMarker)
        #expect(phone.evaluate().action == .markerPresent)
    }

    @Test("Defaults that stay empty after an early launch never clear the keychain")
    func emptyDefaultsAfterEarlyLaunchKeepEstablishedInstall() {
        let phone = EstablishedInstall(locked: true)
        let whileLocked = phone.evaluate()
        #expect(whileLocked.action == .retryLater)
        #expect(!whileLocked.containerKnowsMarker)

        phone.locked = false
        phone.defaultsReadEmpty = true
        let afterUnlock = phone.evaluate()
        #expect(afterUnlock.action == .retryLater)
        #expect(!afterUnlock.containerKnowsMarker)

        phone.defaultsReadEmpty = false
        #expect(phone.evaluate().action == .markerPresent)
    }

    @Test("A reinstall and an unfinished cleanup still clear the keychain")
    func reinstallAndPendingCleanupStillClear() {
        // The container is new and the first marker read succeeds.
        let reinstalled = EstablishedInstall(locked: false)
        reinstalled.defaultsReadEmpty = true
        #expect(reinstalled.evaluate().action == .clearStaleKeys)

        // The latch can only be read from readable defaults, so it wins even
        // after an early launch.
        let unfinished = EstablishedInstall(locked: true)
        #expect(unfinished.evaluate().action == .retryLater)
        unfinished.locked = false
        unfinished.cleanupPending = true
        #expect(unfinished.evaluate().action == .clearStaleKeys)
    }

    @Test("Accessibility migration covers custom services, excludes sharedContent, and retries after any incomplete update")
    func accessibilityMigrationCoversEveryApplicationOwnedService() {
        let primaryService = "chat.bitchat.test-primary"
        var visitedServices: [String] = []

        let completed = KeychainManager
            .migrateAccessibilityForApplicationOwnedServices(
                primaryService: primaryService
            ) { service in
                visitedServices.append(service)
                return service == "chat.bitchat.favorites"
                    ? errSecInteractionNotAllowed
                    : errSecItemNotFound
            }

        #expect(!completed)
        #expect(visitedServices.first == primaryService)
        #expect(Set(visitedServices).isSuperset(of: [
            "\(primaryService).pushExt",
            "chat.bitchat.nostr",
            "chat.bitchat.pushExt",
            "chat.bitchat.favorites",
            "chat.bitchat.outbox"
        ]))
        #expect(!visitedServices.contains("\(primaryService).sharedContent"))
        #expect(!visitedServices.contains("chat.bitchat.sharedContent"))
        #expect(Set(visitedServices).count == visitedServices.count)

        let retryCompleted = KeychainManager
            .migrateAccessibilityForApplicationOwnedServices(
                primaryService: primaryService
            ) { _ in errSecSuccess }
        #expect(retryCompleted)
    }

    @Test("Keychain cleanup is complete only when every owned scope is clean")
    func keychainCleanupRequiresEveryApplicationOwnedService() {
        let primaryService = "chat.bitchat.test-primary"
        var visitedServices: [String] = []

        let partialCleanup = KeychainManager
            .deleteApplicationOwnedKeychainServices(
                primaryService: primaryService
            ) { service in
                visitedServices.append(service)
                return service == "chat.bitchat.outbox"
                    ? errSecInteractionNotAllowed
                    : errSecSuccess
            }

        #expect(!partialCleanup)
        #expect(visitedServices.first == primaryService)
        #expect(Set(visitedServices).isSuperset(of: [
            "\(primaryService).pushExt",
            "\(primaryService).sharedContent",
            "chat.bitchat.nostr",
            "chat.bitchat.pushExt",
            "chat.bitchat.sharedContent",
            "chat.bitchat.favorites",
            "chat.bitchat.outbox"
        ]))
        #expect(Set(visitedServices).count == visitedServices.count)

        let emptyCleanup = KeychainManager
            .deleteApplicationOwnedKeychainServices(
                primaryService: primaryService
            ) { _ in errSecItemNotFound }
        #expect(emptyCleanup)
        #expect(KeychainManager.completedApplicationGroupDelete(status: -34018))
        #expect(!KeychainManager.completedApplicationGroupDelete(
            status: errSecInteractionNotAllowed
        ))
    }

    @Test("Prefix deletion matches only identity keys whose name has the prefix")
    func identityKeyPrefixDeletionMatchesOnlyThePrefix() {
        let items: [[String: Any]] = [
            [kSecAttrAccount as String: "identity_groupKey-aa"],
            [kSecAttrAccount as String: "identity_groupKey-bb"],
            [kSecAttrAccount as String: "identity_groupStoreEncryptionKey"],
            [kSecAttrAccount as String: "groupKey-cc"],
            [kSecAttrService as String: "chat.bitchat"]
        ]
        #expect(KeychainManager.identityAccounts(in: items, withPrefix: "groupKey-")
            == ["identity_groupKey-aa", "identity_groupKey-bb"])

        let manager = PreviewKeychainManager()
        #expect(manager.saveIdentityKey(Data([1]), forKey: "groupKey-aa"))
        #expect(manager.saveIdentityKey(Data([2]), forKey: "noiseStaticKey"))
        #expect(manager.deleteIdentityKeys(withPrefix: "groupKey-"))
        #expect(manager.getIdentityKey(forKey: "groupKey-aa") == nil)
        #expect(manager.getIdentityKey(forKey: "noiseStaticKey") == Data([2]))
    }

    @Test("Preview keychain manager stores identity and service-scoped data in memory")
    func previewKeychainManagerRoundTripsData() {
        let manager = PreviewKeychainManager()
        let identityKey = Data([1, 2, 3, 4])
        let serviceKey = "preview-service"
        let scopedData = Data([9, 8, 7, 6])

        #expect(!manager.verifyIdentityKeyExists())
        #expect(manager.saveIdentityKey(identityKey, forKey: "noiseStaticKey"))
        #expect(manager.getIdentityKey(forKey: "noiseStaticKey") == identityKey)
        #expect(manager.saveIdentityKey(identityKey, forKey: "identity_noiseStaticKey"))
        #expect(manager.verifyIdentityKeyExists())

        if case .success(let stored) = manager.getIdentityKeyWithResult(forKey: "noiseStaticKey") {
            #expect(stored == identityKey)
        } else {
            Issue.record("Expected stored preview identity key")
        }

        if case .success = manager.saveIdentityKeyWithResult(Data([5, 6, 7]), forKey: "ed25519SigningKey") {
        } else {
            Issue.record("Expected preview keychain save to succeed")
        }

        manager.save(key: "blob", data: scopedData, service: serviceKey, accessible: nil)
        #expect(manager.load(key: "blob", service: serviceKey) == scopedData)
        manager.delete(key: "blob", service: serviceKey)
        #expect(manager.load(key: "blob", service: serviceKey) == nil)

        var secretData = Data([4, 3, 2, 1])
        manager.secureClear(&secretData)
        #expect(secretData == Data([4, 3, 2, 1]))

        #expect(manager.deleteIdentityKey(forKey: "noiseStaticKey"))
        #expect(manager.deleteIdentityKey(forKey: "identity_noiseStaticKey"))
        #expect(manager.getIdentityKey(forKey: "noiseStaticKey") == nil)
        #expect(manager.deleteAllKeychainData())

        if case .itemNotFound = manager.getIdentityKeyWithResult(forKey: "ed25519SigningKey") {
        } else {
            Issue.record("Expected preview keychain to be empty after deleteAllKeychainData")
        }
    }

    @Test("Failed reinstall cleanup blocks stale data until a successful retry")
    func failedReinstallCleanupBlocksEveryNamespaceUntilSuccessfulRetry() {
        final class ReconciliationHarness: @unchecked Sendable {
            private let lock = NSLock()
            private var _cleanupCanComplete = false
            private var _attempts = 0
            var manager: PreviewKeychainManager?

            var cleanupCanComplete: Bool {
                get { lock.withLock { _cleanupCanComplete } }
                set { lock.withLock { _cleanupCanComplete = newValue } }
            }
            var attempts: Int { lock.withLock { _attempts } }

            func reconcile() -> Bool {
                let (canComplete, mgr) = lock.withLock {
                    _attempts += 1
                    return (_cleanupCanComplete, manager)
                }
                guard canComplete, let mgr else { return false }
                return mgr.deleteAllKeychainData()
            }
        }

        let gate = KeychainInstallAccessGate()
        let harness = ReconciliationHarness()
        let manager = PreviewKeychainManager(
            installAccessGate: gate,
            reconcileInstallAccess: { harness.reconcile() }
        )
        harness.manager = manager

        let staleIdentity = Data([1, 2, 3])
        let staleFavorite = Data([4, 5, 6])
        let staleOutbox = Data([7, 8, 9])
        let staleCustom = Data([10, 11, 12])
        #expect(manager.saveIdentityKey(
            staleIdentity,
            forKey: "noiseStaticKey"
        ))
        #expect(manager.saveIdentityKey(
            staleIdentity,
            forKey: "identity_noiseStaticKey"
        ))
        #expect(manager.verifyIdentityKeyExists())
        manager.save(
            key: "favorite",
            data: staleFavorite,
            service: "chat.bitchat.favorites",
            accessible: nil
        )
        manager.save(
            key: "outbox",
            data: staleOutbox,
            service: "chat.bitchat.outbox",
            accessible: nil
        )
        manager.save(
            key: "custom",
            data: staleCustom,
            service: "chat.bitchat.future-custom",
            accessible: nil
        )

        gate.block()

        #expect(manager.getIdentityKey(forKey: "noiseStaticKey") == nil)
        #expect(!manager.verifyIdentityKeyExists())
        if case .accessDenied = manager.getIdentityKeyWithResult(
            forKey: "noiseStaticKey"
        ) {
        } else {
            Issue.record("Expected blocked identity read to fail closed")
        }

        for (key, service) in [
            ("favorite", "chat.bitchat.favorites"),
            ("outbox", "chat.bitchat.outbox"),
            ("custom", "chat.bitchat.future-custom")
        ] {
            #expect(manager.load(key: key, service: service) == nil)
            if case .accessDenied = manager.loadWithResult(
                key: key,
                service: service
            ) {
            } else {
                Issue.record(
                    "Expected blocked \(service) read to fail closed"
                )
            }
        }

        #expect(!manager.saveIdentityKey(
            Data([13]),
            forKey: "replacement"
        ))
        if case .accessDenied = manager.saveIdentityKeyWithResult(
            Data([14]),
            forKey: "replacement"
        ) {
        } else {
            Issue.record("Expected blocked identity save to fail closed")
        }

        let failedAttempts = harness.attempts
        #expect(failedAttempts > 0)
        harness.cleanupCanComplete = true

        // The first access retries cleanup synchronously. It must not return
        // any surviving value from before the reinstall.
        #expect(manager.getIdentityKey(forKey: "noiseStaticKey") == nil)
        #expect(harness.attempts == failedAttempts + 1)
        #expect(manager.load(
            key: "favorite",
            service: "chat.bitchat.favorites"
        ) == nil)
        #expect(manager.load(
            key: "outbox",
            service: "chat.bitchat.outbox"
        ) == nil)
        #expect(manager.load(
            key: "custom",
            service: "chat.bitchat.future-custom"
        ) == nil)

        let replacementIdentity = Data([21, 22, 23])
        let replacementCustom = Data([24, 25, 26])
        #expect(manager.saveIdentityKey(
            replacementIdentity,
            forKey: "noiseStaticKey"
        ))
        #expect(manager.getIdentityKey(
            forKey: "noiseStaticKey"
        ) == replacementIdentity)
        manager.save(
            key: "custom",
            data: replacementCustom,
            service: "chat.bitchat.future-custom",
            accessible: nil
        )
        #expect(manager.load(
            key: "custom",
            service: "chat.bitchat.future-custom"
        ) == replacementCustom)
    }

    @Test("Concurrent callers cannot race the install access gate")
    func concurrentCallersDoNotRaceTheGate() {
        let gate = KeychainInstallAccessGate()
        gate.block()

        let recorder = GateReconcileRecorder()
        let reconcileEntered = DispatchSemaphore(value: 0)
        let releaseReconcile = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)

        let reconcile: @Sendable () -> Bool = {
            recorder.started()
            reconcileEntered.signal()
            releaseReconcile.wait()
            recorder.finished()
            return true
        }

        DispatchQueue.global(qos: .userInitiated).async {
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                _ = gate.allowsAccess(reconcile: reconcile)
                completed.signal()
            }
        }

        // The first caller to acquire the gate is now blocked inside the
        // reconcile closure, with reconciliationInProgress set.
        #expect(reconcileEntered.wait(
            timeout: .now() + TestConstants.settleTimeout
        ) == .success)

        // A caller arriving while reconciliation is in flight must fail
        // closed instead of racing the cleanup. A benign closure proves the
        // gate never ran a second cleanup: a regression flips the flag and
        // fails the expectation instead of deadlocking on the shared blocking
        // reconcile closure.
        var mustNotRun = false
        #expect(!gate.allowsAccess(reconcile: {
            mustNotRun = true
            return true
        }))
        #expect(!mustNotRun)

        releaseReconcile.signal()
        for _ in 0..<16 {
            #expect(completed.wait(
                timeout: .now() + TestConstants.settleTimeout
            ) == .success)
        }

        // The gate must have serialized the reconciliation: exactly one
        // caller ran the closure, and no two callers ever ran it at once.
        #expect(recorder.reconcileCount == 1)
        #expect(recorder.maxConcurrent == 1)
    }

    @Test("Re-entering the gate from reconcile fails closed without a second cleanup")
    func reentrantReconcileFailsClosed() {
        let gate = KeychainInstallAccessGate()
        gate.block()

        let enteredReconcile = DispatchSemaphore(value: 0)
        let reentryReturned = DispatchSemaphore(value: 0)
        let secondReconcileRan = DispatchSemaphore(value: 0)
        let outerCompleted = DispatchSemaphore(value: 0)

        let reconcile: @Sendable () -> Bool = {
            enteredReconcile.signal()
            // Deliberate contract violation: calling back into the gate from
            // inside the reconcile closure. `reconcile` runs outside the lock,
            // so this must not deadlock; it observes the in-flight
            // reconciliation and fails closed without starting a second
            // cleanup.
            _ = gate.allowsAccess(reconcile: {
                secondReconcileRan.signal()
                return true
            })
            reentryReturned.signal()
            return true
        }

        DispatchQueue.global().async {
            _ = gate.allowsAccess(reconcile: reconcile)
            outerCompleted.signal()
        }

        #expect(enteredReconcile.wait(
            timeout: .now() + TestConstants.settleTimeout
        ) == .success)

        // The re-entrant call returns promptly rather than deadlocking...
        #expect(reentryReturned.wait(
            timeout: .now() + TestConstants.settleTimeout
        ) == .success)
        // ...fails closed, and never runs a second reconciliation. Negative
        // wait, so the short named window is intentional.
        #expect(secondReconcileRan.wait(
            timeout: .now() + TestConstants.negativeWaitWindow
        ) == .timedOut)

        // The outer cleanup still completes and restores access.
        #expect(outerCompleted.wait(
            timeout: .now() + TestConstants.settleTimeout
        ) == .success)
        var reconcileCount = 0
        #expect(gate.allowsAccess(reconcile: {
            reconcileCount += 1
            return true
        }))
        #expect(reconcileCount == 0)
    }
}

/// Records reconcile-closure overlap across threads so a test can assert the
/// install access gate serializes reconciliation.
private final class GateReconcileRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedReconcileCount = 0
    private var storedActive = 0
    private var storedMaxConcurrent = 0

    func started() {
        lock.lock()
        storedReconcileCount += 1
        storedActive += 1
        storedMaxConcurrent = max(storedMaxConcurrent, storedActive)
        lock.unlock()
    }

    func finished() {
        lock.lock()
        storedActive -= 1
        lock.unlock()
    }

    var reconcileCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedReconcileCount
    }

    var maxConcurrent: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedMaxConcurrent
    }
}

/// An install with a marker in both places. While locked, the keychain reports
/// the lock and the defaults silently read as empty.
private final class EstablishedInstall {
    var locked: Bool
    var defaultsReadEmpty = false
    var cleanupPending = false
    var unlocksAfterNextRead = false
    private let check = KeychainInstallLifecycleCheck()

    init(locked: Bool) {
        self.locked = locked
    }

    func evaluate() -> (action: KeychainInstallLifecycleAction, containerKnowsMarker: Bool) {
        check.evaluate(
            readKeychainMarker: {
                defer { finishRead() }
                return locked ? .deviceLocked : .success(Data([1]))
            },
            readContainer: {
                defer { finishRead() }
                let readable = !locked && !defaultsReadEmpty
                return (knowsMarker: readable, cleanupPending: readable && cleanupPending)
            }
        )
    }

    private func finishRead() {
        guard unlocksAfterNextRead else { return }
        unlocksAfterNextRead = false
        locked = false
    }
}
