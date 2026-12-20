import Foundation
import Testing
@testable import bitchat

@Suite("BLE background wake coordinator tests")
struct BLEBackgroundWakeCoordinatorTests {
    private final class FakeTaskProvider: @unchecked Sendable {
        private let lock = NSLock()
        private var nextToken: UInt = 1
        private var beganTokens: [UInt] = []
        private var endedTokens: [UInt] = []
        private var expirationHandlers: [UInt: @Sendable () -> Void] = [:]

        var began: [UInt] { lock.withLock { beganTokens } }
        var ended: [UInt] { lock.withLock { endedTokens } }

        func makeProvider() -> BLEBackgroundWakeCoordinator.Provider {
            BLEBackgroundWakeCoordinator.Provider(
                beginTask: { [weak self] _, expirationHandler in
                    guard let self else { return 0 }
                    return self.lock.withLock {
                        let token = self.nextToken
                        self.nextToken += 1
                        self.beganTokens.append(token)
                        self.expirationHandlers[token] = expirationHandler
                        return token
                    }
                },
                endTask: { [weak self] token in
                    guard let self else { return }
                    self.lock.withLock {
                        self.endedTokens.append(token)
                    }
                }
            )
        }

        func fireExpiration(for token: UInt) {
            let handler = lock.withLock { expirationHandlers[token] }
            handler?()
        }
    }

    @Test("coalesces overlapping extend calls into a single OS task and ends cleanly")
    @MainActor
    func coalescesOverlappingExtensionsAndEndsCleanly() {
        let fake = FakeTaskProvider()
        let coordinator = BLEBackgroundWakeCoordinator(
            provider: fake.makeProvider(),
            minDuration: 0.05
        )

        coordinator.extendWakeWindow(reason: "discover", duration: 5.0)
        coordinator.extendWakeWindow(reason: "connect", duration: 5.0)
        coordinator.extendWakeWindow(reason: "services", duration: 5.0)

        #expect(coordinator.isActive)
        #expect(fake.began == [1])
        #expect(fake.ended.isEmpty)

        coordinator.endWakeWindow()

        #expect(!coordinator.isActive)
        #expect(fake.ended == [1])
    }

    @Test("auto-releases lease after bounded duration elapses")
    @MainActor
    func autoReleasesAfterDurationElapses() async {
        let fake = FakeTaskProvider()
        let coordinator = BLEBackgroundWakeCoordinator(
            provider: fake.makeProvider(),
            minDuration: 0.02
        )

        coordinator.extendWakeWindow(reason: "bg-prep", duration: 0.04)
        #expect(coordinator.isActive)
        #expect(fake.began == [1])

        for _ in 0..<40 {
            if !coordinator.isActive && fake.ended == [1] { break }
            try? await Task.sleep(for: .milliseconds(15))
        }

        #expect(!coordinator.isActive)
        #expect(fake.ended == [1])
    }

    @Test("system expiration releases only its matching acquisition")
    @MainActor
    func systemExpirationReleasesMatchingAcquisitionOnly() {
        let fake = FakeTaskProvider()
        let coordinator = BLEBackgroundWakeCoordinator(
            provider: fake.makeProvider(),
            minDuration: 0.05
        )

        coordinator.extendWakeWindow(reason: "first", duration: 5.0)
        #expect(fake.began == [1])

        // End the first lease and start a second lease.
        coordinator.endWakeWindow()
        #expect(fake.ended == [1])

        coordinator.extendWakeWindow(reason: "second", duration: 5.0)
        #expect(fake.began == [1, 2])

        // A delayed expiration callback from token 1 must not kill token 2.
        fake.fireExpiration(for: 1)
        #expect(coordinator.isActive)
        #expect(fake.ended == [1])

        // Expiration for token 2 ends token 2 immediately.
        fake.fireExpiration(for: 2)
        #expect(!coordinator.isActive)
        #expect(fake.ended == [1, 2])
    }
}
