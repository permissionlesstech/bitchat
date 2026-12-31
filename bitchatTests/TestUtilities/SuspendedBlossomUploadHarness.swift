import Foundation
@testable import bitchat

/// Holds requests until the test supplies a response. With `failOnCancel` off,
/// a cancelled upload can still receive a late response from the server.
final class SuspendedBlossomUploadHarness: @unchecked Sendable {
    private typealias Continuation = CheckedContinuation<(Data, Int), Error>
    private let lock = NSLock()
    private let failOnCancel: Bool
    private var entries: [(id: UUID, continuation: Continuation)] = []
    private var started = 0
    private var cancelled = 0

    init(failOnCancel: Bool = true) {
        self.failOnCancel = failOnCancel
    }

    var startedCount: Int {
        lock.withLock { started }
    }

    var cancelledCount: Int {
        lock.withLock { cancelled }
    }

    private func performRequest() async throws -> (Data, Int) {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                started += 1
                entries.append((id: id, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled += 1
            if self.failOnCancel,
               let index = self.entries.firstIndex(where: { $0.id == id }) {
                let entry = self.entries.remove(at: index)
                self.lock.unlock()
                entry.continuation.resume(throwing: CancellationError())
            } else {
                self.lock.unlock()
            }
        }
    }

    func resumeNext(urlString: String) {
        lock.lock()
        guard !entries.isEmpty else {
            lock.unlock()
            return
        }
        let entry = entries.removeFirst()
        lock.unlock()
        let json = "{\"url\":\"\(urlString)\"}"
        entry.continuation.resume(returning: (Data(json.utf8), 200))
    }

    @MainActor
    func makeService(defaults: UserDefaults) -> BlossomMediaService {
        BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in try await self.performRequest() },
                now: { Date() }
            )
        )
    }
}
