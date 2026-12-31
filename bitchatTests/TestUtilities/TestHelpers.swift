//
// TestHelpers.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import CryptoKit
import Testing
import BitFoundation
@testable import bitchat

final class TestHelpers {

    // MARK: - Message Creation
    
    static func createTestMessage(
        content: String = TestConstants.testMessage1,
        sender: String = TestConstants.testNickname1,
        senderPeerID: PeerID = PeerID(str: UUID().uuidString),
        isPrivate: Bool = false,
        recipientNickname: String? = nil,
        mentions: [String]? = nil
    ) -> BitchatMessage {
        return BitchatMessage(
            id: UUID().uuidString,
            sender: sender,
            content: content,
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: isPrivate,
            recipientNickname: recipientNickname,
            senderPeerID: senderPeerID,
            mentions: mentions
        )
    }
    
    static func createTestPacket(
        type: UInt8 = 0x01,
        senderID: PeerID = PeerID(str: UUID().uuidString),
        recipientID: PeerID? = nil,
        payload: Data = Data("test payload".utf8),
        signature: Data? = nil,
        ttl: UInt8 = 3
    ) -> BitchatPacket {
        return BitchatPacket(
            type: type,
            senderID: Data(senderID.id.utf8),
            recipientID: recipientID?.id.data(using: .utf8),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: signature,
            ttl: ttl
        )
    }
    
    // MARK: - Data Generation
    
    static func generateRandomData(length: Int) -> Data {
        var data = Data(count: length)
        _ = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, length, bytes.baseAddress!)
        }
        return data
    }

    // MARK: - Async Helpers
    
    /// Wait for work already submitted to the main queue, such as the
    /// initial channel selection delivered by Combine during startup.
    @MainActor
    static func waitForMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    static func waitFor(_ condition: () -> Bool, timeout: TimeInterval = TestConstants.settleTimeout) async throws {
        let start = Date()
        while !condition() {
            if Date().timeIntervalSince(start) > timeout {
                throw TestError.timeout
            }
            try await sleep(0.01)
        }
    }

    @MainActor
    static func waitUntil(
        _ condition: @MainActor () -> Bool,
        timeout: TimeInterval = TestConstants.settleTimeout,
        pollInterval: TimeInterval = 0.01
    ) async -> Bool {
        let start = Date()
        while !condition() {
            if Date().timeIntervalSince(start) > timeout {
                return condition()
            }
            try? await sleep(pollInterval)
        }
        return true
    }

    // MARK: - Teardown Helpers

    /// Releases the object that `makeOwner` returns on a background thread,
    /// and checks that `deinit` stops its timers on the main thread.
    ///
    /// The main thread is blocked during the release, so it cannot stop a
    /// timer yet. A timer that is no longer valid right after the release was
    /// stopped on the background thread.
    @MainActor
    static func expectTimersStopOnMain(
        count: Int,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ makeOwner: @MainActor () async throws -> some AnyObject
    ) async rethrows {
        let box = OwnerBox(try await makeOwner())
        let timers = box.timers
        #expect(timers.count == count, sourceLocation: sourceLocation)
        #expect(timers.allSatisfy { $0.isValid }, sourceLocation: sourceLocation)

        box.releaseOffMain()
        #expect(box.isDeallocated, sourceLocation: sourceLocation)
        #expect(
            timers.allSatisfy { $0.isValid },
            "deinit stopped a timer on the background thread",
            sourceLocation: sourceLocation
        )

        await waitForMainQueueTurn()
        #expect(timers.allSatisfy { !$0.isValid }, sourceLocation: sourceLocation)
    }

    private final class OwnerBox: @unchecked Sendable {
        private var owner: AnyObject?
        private weak var weakOwner: AnyObject?

        init(_ owner: AnyObject) {
            self.owner = owner
            weakOwner = owner
        }

        var isDeallocated: Bool { weakOwner == nil }

        /// The timers are private, so read them by reflection.
        var timers: [Timer] {
            guard let owner else { return [] }
            return Mirror(reflecting: owner).children.compactMap { $0.value as? Timer }
        }

        /// Uses a new thread, because a busy global queue could delay the
        /// release while the main thread waits.
        func releaseOffMain() {
            let released = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                self.owner = nil
                released.signal()
            }
            released.wait()
        }
    }
}

enum TestError: Error {
    case timeout
}

// MARK: - Private chat seeding (ConversationStore migration)

extension ChatViewModel {
    /// Test-only replacement for the deleted `privateChats` setter: seeds a
    /// peer's chat through the single-writer `ConversationStore` intents
    /// (upsert keeps re-seeding with updated copies working the way the old
    /// dictionary assignment did).
    @MainActor
    func seedPrivateChat(_ messages: [BitchatMessage], for peerID: PeerID) {
        _ = conversations.conversation(for: .directPeer(peerID))
        for message in messages {
            conversations.upsertByID(message, in: .directPeer(peerID))
        }
    }

    /// Test-only replacement for the deleted `messages` setter: seeds a
    /// public channel's conversation through the single-writer
    /// `ConversationStore` intents (upsert keeps re-seeding with updated
    /// copies working the way the old array assignment did).
    @MainActor
    func seedPublicMessages(_ messages: [BitchatMessage], for channel: ChannelID = .mesh) {
        for message in messages {
            conversations.upsertByID(message, in: ConversationID(channelID: channel))
        }
    }

}

func sleep(_ seconds: TimeInterval) async throws {
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

/// Coordinates parallel Swift Testing suites that access process-wide singletons
/// (`FavoritesPersistenceService.shared`, `BlossomMediaService` encrypted cache,
/// `TransferProgressManager.shared`, `NostrPeerInteropStore.shared`,
/// `LocationChannelManager.shared`, `UserDefaults.standard`, `Application Support/files/`)
/// against destructive global wipes (`panicClearAllData()`, `resetForPanic()`).
@MainActor
final class SharedStateTestGate {
    static let shared = SharedStateTestGate()

    private enum Waiter {
        case shared(CheckedContinuation<Void, Never>)
        case exclusive(CheckedContinuation<Void, Never>)
    }

    private var activeSharedCount = 0
    private var isExclusiveActive = false
    private var waiters: [Waiter] = []

    @discardableResult
    func withSharedAccess<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        await acquireShared()
        defer { releaseShared() }
        return try await operation()
    }

    @discardableResult
    func withExclusiveAccess<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        await acquireExclusive()
        defer { releaseExclusive() }
        return try await operation()
    }

    private var hasPendingExclusiveWaiter: Bool {
        waiters.contains {
            if case .exclusive = $0 { return true }
            return false
        }
    }

    private func acquireShared() async {
        if !isExclusiveActive && !hasPendingExclusiveWaiter {
            activeSharedCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(.shared(continuation))
        }
    }

    private func releaseShared() {
        activeSharedCount -= 1
        drainWaitersIfPossible()
    }

    private func acquireExclusive() async {
        if !isExclusiveActive && activeSharedCount == 0 {
            isExclusiveActive = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(.exclusive(continuation))
        }
    }

    private func releaseExclusive() {
        isExclusiveActive = false
        drainWaitersIfPossible()
    }

    private func drainWaitersIfPossible() {
        guard !isExclusiveActive, !waiters.isEmpty else { return }
        if case .exclusive(let continuation) = waiters[0] {
            guard activeSharedCount == 0 else { return }
            waiters.removeFirst()
            isExclusiveActive = true
            continuation.resume()
            return
        }
        while let first = waiters.first {
            guard case .shared(let continuation) = first else { break }
            waiters.removeFirst()
            activeSharedCount += 1
            continuation.resume()
        }
    }
}
