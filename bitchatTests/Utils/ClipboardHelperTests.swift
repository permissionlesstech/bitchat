//
// ClipboardHelperTests.swift
// bitchatTests
//
// Tests for macOS clipboard concealment, expiry, and panic clearing
//

#if os(macOS)
import AppKit
import Testing
@testable import bitchat

@MainActor
struct ClipboardHelperTests {
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    @MainActor
    private final class SleepGate {
        var durations: [Duration] = []
        private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

        func sleep(_ duration: Duration) async {
            let id = durations.count
            durations.append(duration)
            await withCheckedContinuation { waiters[id] = $0 }
        }

        func resume(_ id: Int) {
            waiters.removeValue(forKey: id)?.resume()
        }

        func cancelAll() {
            for id in Array(waiters.keys) {
                resume(id)
            }
        }
    }

    @Test func copyConcealsBeforeStringAndExpiresAfter120Seconds() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let gate = SleepGate()
        defer { gate.cancelAll() }
        let controller = MacClipboardController(pasteboard: pasteboard, sleep: { await gate.sleep($0) })

        controller.copy("cashuA-secret-token")

        #expect(pasteboard.string(forType: .string) == "cashuA-secret-token")
        #expect(pasteboard.data(forType: Self.transientType) == Data())
        #expect(pasteboard.data(forType: Self.concealedType) == Data())
        #expect(Array((pasteboard.types ?? []).prefix(3)) == [Self.transientType, Self.concealedType, .string])
        try #require(await TestHelpers.waitUntil { gate.durations.count == 1 })
        #expect(gate.durations == [.seconds(120)])

        let task = controller.pendingTask
        #expect(task != nil)
        gate.resume(0)
        await task?.value

        #expect(controller.pendingTask == nil)
        #expect(pasteboard.string(forType: .string) == nil)
        #expect(pasteboard.data(forType: Self.transientType) == nil)
        #expect(pasteboard.data(forType: Self.concealedType) == nil)
    }

    @Test func copyPreservesSubsequentExternalCopyOnExpiry() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let gate = SleepGate()
        defer { gate.cancelAll() }
        let controller = MacClipboardController(pasteboard: pasteboard, sleep: { await gate.sleep($0) })

        controller.copy("identity-backup-code")
        try #require(await TestHelpers.waitUntil { gate.durations.count == 1 })
        let task = controller.pendingTask

        pasteboard.clearContents()
        pasteboard.setString("user-copied-from-browser", forType: .string)
        let externalChangeCount = pasteboard.changeCount

        gate.resume(0)
        await task?.value

        #expect(controller.pendingTask == nil)
        #expect(pasteboard.changeCount == externalChangeCount)
        #expect(pasteboard.string(forType: .string) == "user-copied-from-browser")
    }

    @Test func secondCopyCancelsFirstPendingTaskAndExpiresSecond() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let gate = SleepGate()
        defer { gate.cancelAll() }
        let controller = MacClipboardController(pasteboard: pasteboard, sleep: { await gate.sleep($0) })

        controller.copy("first-secret")
        try #require(await TestHelpers.waitUntil { gate.durations.count == 1 })
        let firstTask = controller.pendingTask

        controller.copy("second-secret")
        #expect(firstTask?.isCancelled == true)
        gate.resume(0)
        await firstTask?.value

        #expect(controller.pendingTask != nil)
        #expect(pasteboard.string(forType: .string) == "second-secret")
        try #require(await TestHelpers.waitUntil { gate.durations.count == 2 })

        let secondTask = controller.pendingTask
        gate.resume(1)
        await secondTask?.value

        #expect(controller.pendingTask == nil)
        #expect(pasteboard.string(forType: .string) == nil)
    }

    @Test func clearForPanicCancelsPendingTaskAndClearsAfterExternalCopy() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let gate = SleepGate()
        defer { gate.cancelAll() }
        let controller = MacClipboardController(pasteboard: pasteboard, sleep: { await gate.sleep($0) })

        controller.copy("cashuA-token")
        try #require(await TestHelpers.waitUntil { gate.durations.count == 1 })
        let task = controller.pendingTask

        pasteboard.clearContents()
        pasteboard.setString("newer-clipboard-entry", forType: .string)
        controller.clearForPanic()

        #expect(task?.isCancelled == true)
        #expect(controller.pendingTask == nil)
        gate.resume(0)
        await task?.value

        #expect(pasteboard.string(forType: .string) == nil)
    }
}
#endif
