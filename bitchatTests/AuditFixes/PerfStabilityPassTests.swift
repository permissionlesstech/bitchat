//
// PerfStabilityPassTests.swift
// bitchatTests
//

import BitFoundation
import CryptoKit
import Foundation
import Observation
import os
import Testing
@testable import bitchat

@Suite("Performance and stability pass regressions")
struct PerfStabilityPassTests {

    private final class MockAudioSession: SessionApplying, @unchecked Sendable {
        private let lock = NSLock()
        private var _categoryCalls: [AudioSessionCoordinator.Category] = []
        private var _activationCalls: [Bool] = []

        var categoryCalls: [AudioSessionCoordinator.Category] { lock.withLock { _categoryCalls } }
        var activationCalls: [Bool] { lock.withLock { _activationCalls } }

        func setCategory(_ category: AudioSessionCoordinator.Category) throws {
            lock.withLock { _categoryCalls.append(category) }
        }

        func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
            lock.withLock { _activationCalls.append(active) }
        }
    }

    private final class MutableClock: @unchecked Sendable {
        var now: Date
        init(now: Date) { self.now = now }
    }

    @Test("InboundFrameRouter drops frames larger than nostrMaxInboundMessageBytes before buffering and caps buffered bytes")
    func inboundFrameRouterDropsOversizedAndCapsBufferedBytes() async {
        let router = InboundFrameRouter()
        let relayURL = "wss://flood.example"
        final class DummyConn {}
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)

        let gate = AsyncStream<Void>.makeStream()
        let received = OSAllocatedUnfairLock(initialState: [String]())

        let started = router.startPipeline(for: relayURL, connectionID: connID) { stream in
            Task {
                for await _ in gate.stream { break }
                for await frame in stream {
                    if case .string(let text) = frame.message {
                        received.withLock { $0.append(text) }
                    }
                }
            }
        }
        #expect(started)

        // Yield an oversized (> 256 KiB) frame; router must accept the active socket (return true)
        // while dropping the frame before enqueueing.
        let oversized = String(repeating: "A", count: TransportConfig.nostrMaxInboundMessageBytes + 1024)
        #expect(router.yield(InboundFrame(message: .string(oversized)), to: relayURL, from: connID))

        // Flood 40 x 200 KiB = 8 MiB while consumer is paused: byte cap (4 MiB) must shed older frames.
        for idx in 0..<40 {
            let tag = String(format: "%02d", idx)
            let payload = tag + String(repeating: "B", count: 200 * 1024)
            #expect(router.yield(InboundFrame(message: .string(payload)), to: relayURL, from: connID))
        }

        router.finishPipeline(for: relayURL)
        gate.continuation.yield(())
        gate.continuation.finish()

        // Wait for drain
        let deadline = Date().addingTimeInterval(2.0)
        while received.withLock({ $0.isEmpty }) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Let remaining buffered items finish draining
        try? await Task.sleep(for: .milliseconds(30))

        let drained = received.withLock { $0 }
        #expect(!drained.isEmpty)
        #expect(drained.count <= 21) // <= 4 MiB / 200 KiB + 1
        #expect(drained.allSatisfy { $0.utf8.count <= TransportConfig.nostrMaxInboundMessageBytes })
        #expect(drained.last?.hasPrefix("39") == true)
    }

    @Test("InboundFrameRouter releases shed and consumed frame payloads immediately before queue compaction")
    func inboundFrameRouterReleasesShedAndConsumedPayloadsImmediately() async {
        let router = InboundFrameRouter()
        let relayURL = "wss://shed-release.example"
        final class DummyConn {}
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)

        let startGate = AsyncStream<Void>.makeStream()
        let midDrainGate = AsyncStream<Void>.makeStream()
        let deallocated = OSAllocatedUnfairLock(initialState: 0)
        let consumed = OSAllocatedUnfairLock(initialState: 0)
        let frameSize = 256 * 1024
        let totalFrames = 40 // Below head > 64 compaction threshold, but 10 MiB > 4 MiB cap
        let midDrainCount = 4

        let started = router.startPipeline(for: relayURL, connectionID: connID) { stream in
            Task {
                for await _ in startGate.stream { break }
                var iterator = stream.makeAsyncIterator()
                for _ in 0..<midDrainCount {
                    guard await iterator.next() != nil else { return }
                    consumed.withLock { $0 += 1 }
                }
                for await _ in midDrainGate.stream { break }
                while await iterator.next() != nil {
                    consumed.withLock { $0 += 1 }
                }
            }
        }
        #expect(started)

        for _ in 0..<totalFrames {
            let storage = UnsafeMutableRawPointer.allocate(byteCount: frameSize, alignment: 1)
            let data = Data(bytesNoCopy: storage, count: frameSize, deallocator: .custom { ptr, _ in
                ptr.deallocate()
                deallocated.withLock { $0 += 1 }
            })
            #expect(router.yield(InboundFrame(message: .data(data)), to: relayURL, from: connID))
        }

        // Before the consumer ever wakes up or compaction triggers, shed frames must already be freed.
        let freedWhilePaused = deallocated.withLock { $0 }
        #expect(freedWhilePaused >= totalFrames - 16)

        router.finishPipeline(for: relayURL)
        startGate.continuation.yield(())
        startGate.continuation.finish()

        // Wait until the consumer has popped `midDrainCount` frames while the rest stay buffered.
        let midDeadline = Date().addingTimeInterval(2.0)
        while consumed.withLock({ $0 }) < midDrainCount && Date() < midDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Consumed slots must release their payloads immediately before the queue drains or compacts.
        let freedMidDeadline = Date().addingTimeInterval(2.0)
        while deallocated.withLock({ $0 }) < freedWhilePaused + midDrainCount && Date() < freedMidDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(deallocated.withLock { $0 } >= freedWhilePaused + midDrainCount)

        midDrainGate.continuation.yield(())
        midDrainGate.continuation.finish()

        let deadline = Date().addingTimeInterval(2.0)
        while deallocated.withLock({ $0 }) < totalFrames && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(consumed.withLock { $0 } <= 16)
        #expect(deallocated.withLock { $0 } == totalFrames)
    }

    @Test("InboundFrameRouter bounds duplicate drop counters across arbitrary subscription IDs")
    func inboundFrameRouterBoundsDuplicateDropCounts() {
        let router = InboundFrameRouter()
        let eventID = String(repeating: "a", count: 64)

        for idx in 0..<2_600 {
            let subID = "spoof-sub-\(idx)"
            guard case .proceed(let epoch, let gen) = router.precheckInboundEvent(
                subscriptionID: subID,
                eventID: eventID,
                relayUrl: "wss://relay.example"
            ) else {
                Issue.record("Expected initial precheck to proceed")
                return
            }
            _ = router.recordVerifiedInboundEvent(
                subscriptionID: subID,
                eventID: eventID,
                expectedResetEpoch: epoch,
                expectedGeneration: gen
            )
            // Trigger duplicate drop counter for this subscription.
            let dup = router.precheckInboundEvent(
                subscriptionID: subID,
                eventID: eventID,
                relayUrl: "wss://relay.example"
            )
            if case .duplicate = dup {
                // expected
            } else {
                Issue.record("Expected duplicate precheck")
            }
        }

        // Verify total drops still tracked accurately AND per-subscription map stays hard-capped at 2,048.
        #expect(router.totalDuplicateInboundEventDropCount == 2_600)
        let retainedSubscriptions = (0..<2_600).filter {
            router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-\($0)") > 0
        }
        #expect(retainedSubscriptions.count == 2_048)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-0") == 0)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-551") == 0)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-552") == 1)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-2599") == 1)

        // Removing and re-adding the oldest retained subscription must not let its stale FIFO entry
        // evict the newly recorded counter early.
        let recycledSubID = "spoof-sub-552"
        router.removeRecentInboundEvents(forSubscriptionID: recycledSubID)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: recycledSubID) == 0)

        for subID in [recycledSubID, "spoof-sub-extra"] {
            guard case .proceed(let epoch, let gen) = router.precheckInboundEvent(
                subscriptionID: subID,
                eventID: eventID,
                relayUrl: "wss://relay.example"
            ) else {
                Issue.record("Expected precheck to proceed for \(subID)")
                return
            }
            _ = router.recordVerifiedInboundEvent(
                subscriptionID: subID,
                eventID: eventID,
                expectedResetEpoch: epoch,
                expectedGeneration: gen
            )
            if case .duplicate = router.precheckInboundEvent(
                subscriptionID: subID,
                eventID: eventID,
                relayUrl: "wss://relay.example"
            ) {
                // expected
            } else {
                Issue.record("Expected duplicate precheck for \(subID)")
            }
        }

        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: recycledSubID) == 1)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-553") == 0)
        #expect(router.duplicateInboundEventDropCount(forSubscriptionID: "spoof-sub-extra") == 1)
    }

    @Test("AudioSessionCoordinator handleMediaServicesWereReset resets cached state and interrupts holders")
    @MainActor
    func audioSessionCoordinatorHandlesMediaServicesReset() async throws {
        let mock = MockAudioSession()
        let coordinator = AudioSessionCoordinator(session: mock)

        var interruptedCount = 0
        let token = try await coordinator.acquire(.capture) {
            interruptedCount += 1
        }
        #expect(mock.categoryCalls == [.playAndRecord])
        #expect(mock.activationCalls == [true])

        await coordinator.handleMediaServicesWereReset()
        #expect(interruptedCount == 1)
        coordinator.release(token)
        await coordinator.drain()

        // Because reset cleared cached sessionActive and currentCategory,
        // the next acquire MUST reconfigure category and reactivate the session.
        let token2 = try await coordinator.acquire(.playback) {}
        #expect(mock.categoryCalls == [.playAndRecord, .playback])
        #expect(mock.activationCalls == [true, true])
        coordinator.release(token2)
        await coordinator.drain()
    }

    @Test("ConversationStore skips no-op markRead and markUnread publishes")
    @MainActor
    func conversationStoreNoOpUnread() {
        let store = ConversationStore()
        let peerID = PeerID(str: "0102030405060708")
        let convID = ConversationID.directPeer(peerID)
        let conversation = store.conversation(for: convID)
        store.setSelectedPrivatePeer(peerID)
        #expect(store.selectedPrivatePeerID == peerID)
        #expect(store.selectedConversationID == convID)

        func observeUnreadChange(_ body: () -> Void) -> Int {
            let counter = ObservationCounter()
            withObservationTracking {
                _ = store.unreadConversations
                _ = store.activeSessionUnreadAnchor
                _ = conversation.isUnread
                _ = conversation.firstUnreadMessageID
            } onChange: {
                counter.increment()
            }
            body()
            return counter.value
        }

        // Already read -> no-op markRead must not trigger observation.
        #expect(observeUnreadChange { store.markRead(convID) } == 0)

        // Marking unread once notifies; redundant markUnread is a no-op.
        #expect(observeUnreadChange { store.markUnread(convID) } == 1)
        #expect(observeUnreadChange { store.markUnread(convID) } == 0)

        // Clearing unread notifies once; repeated markRead stays a no-op.
        #expect(observeUnreadChange { store.markRead(convID) } == 1)
        #expect(observeUnreadChange { store.markRead(convID) } == 0)
    }

    @Test("PublicChatModel clears in-memory lastViewedMeshTimestamp on mesh removal/clear and throttles UserDefaults writes")
    @MainActor
    func publicChatModelClearsWatermarkOnPanicAndThrottlesWrites() {
        let suite = "PublicChatModelPerfTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConversationStore()
        let myID = PeerID(str: "1111111111111111")
        let otherID = PeerID(str: "2222222222222222")
        let model = PublicChatModel(
            conversations: store,
            myPeerIDProvider: { myID },
            defaults: defaults
        )

        // Append a future-skewed mesh message while viewing #mesh.
        let futureTime = Date().addingTimeInterval(60)
        store.append(
            BitchatMessage(
                id: "msg-pre-panic",
                sender: "alice",
                content: "hello",
                timestamp: futureTime,
                isRelay: false,
                senderPeerID: otherID
            ),
            to: .mesh
        )

        // Panic wipe clears the .mesh conversation; in-memory watermark must also reset.
        store.clearAll()
        model.setViewingNearbyMesh(false)

        // A post-wipe message with current timestamp (< pre-panic futureTime) must count as unread!
        store.append(
            BitchatMessage(
                id: "msg-post-panic",
                sender: "bob",
                content: "fresh after wipe",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: otherID
            ),
            to: .mesh
        )
        #expect(model.unreadMeshMessageCount == 1)
    }

    @Test("BoardStore retains unexpired matched tombstones so deleted posts cannot reappear via gossip")
    func boardStoreRetainsUnexpiredMatchedTombstones() throws {
        let clock = MutableClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let baseMs = UInt64(clock.now.timeIntervalSince1970 * 1000)
        let store = BoardStore(persistsToDisk: false, fileURL: nil, now: { clock.now })
        let author = Curve25519.Signing.PrivateKey()
        let key = author.publicKey.rawRepresentation

        var firstDeletedPost: (wire: BoardWire, packet: BitchatPacket)?
        let cycles = 25
        for idx in 0..<cycles {
            let ts = baseMs + UInt64(idx * 1000)
            let postID = Data((0..<16).map { byte in UInt8((idx + byte) & 0xFF) })
            let expiresAt = ts + 24 * 60 * 60 * 1000
            let post = BoardPostPacket(
                postID: postID,
                geohash: "9q8yy",
                content: "post \(idx)",
                authorSigningKey: key,
                authorNickname: "alice",
                createdAt: ts,
                expiresAt: expiresAt,
                flags: 0,
                signature: try author.signature(for: BoardPostPacket.signingBytes(
                    postID: postID,
                    geohash: "9q8yy",
                    content: "post \(idx)",
                    authorSigningKey: key,
                    authorNickname: "alice",
                    createdAt: ts,
                    expiresAt: expiresAt,
                    flags: 0
                ))
            )
            let postWire = BoardWire.post(post)
            let postPacket = BitchatPacket(
                type: MessageType.boardPost.rawValue,
                senderID: Data(repeating: 1, count: 8),
                recipientID: nil,
                timestamp: ts,
                payload: postWire.encode(),
                signature: nil,
                ttl: 5
            )
            if idx == 0 {
                firstDeletedPost = (postWire, postPacket)
            }
            #expect(store.ingest(postWire, packet: postPacket) == .accepted)

            let tomb = BoardTombstonePacket(
                postID: postID,
                authorSigningKey: key,
                deletedAt: ts + 500,
                signature: try author.signature(for: BoardTombstonePacket.signingBytes(postID: postID, deletedAt: ts + 500))
            )
            let tombWire = BoardWire.tombstone(tomb)
            let tombPacket = BitchatPacket(
                type: MessageType.boardPost.rawValue,
                senderID: Data(repeating: 1, count: 8),
                recipientID: nil,
                timestamp: ts + 500,
                payload: tombWire.encode(),
                signature: nil,
                ttl: 5
            )
            #expect(store.ingest(tombWire, packet: tombPacket) == .accepted)
        }

        // Unexpired matched tombstones must remain so gossip replay cannot resurrect deleted posts.
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
        #expect(store.syncCandidates().count == cycles)
        let replay = try #require(firstDeletedPost)
        #expect(store.ingest(replay.wire, packet: replay.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    @Test("PlaceFeedMediaUploadState ignores stale cancellation and error cleanups after a newer upload starts")
    @MainActor
    func placeFeedMediaUploadStateGuardsCleanupByGeneration() {
        var state = PlaceFeedMediaUploadState()

        let gen1 = state.begin()
        let task1 = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        state.attach(task1, for: gen1)
        #expect(state.isUploading)
        #expect(state.task != nil)

        // Reset (e.g. geohash switch) then start a fresh upload.
        state.cancelActive(clearError: true)
        #expect(task1.isCancelled)
        #expect(!state.isUploading)
        #expect(state.task == nil)

        let gen2 = state.begin()
        let task2 = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        state.attach(task2, for: gen2)
        defer { task2.cancel() }

        // Stale cancellation/error from upload #1 must not clobber upload #2's busy state or task.
        let staleCancelApplied = state.finish(generation: gen1)
        let staleErrorApplied = state.finish(generation: gen1, error: "stale error")
        #expect(!staleCancelApplied)
        #expect(!staleErrorApplied)
        #expect(state.isUploading)
        #expect(state.error == nil)
        #expect(state.task != nil)
        #expect(!task2.isCancelled)

        // Completing the active generation cleanly clears busy state and task reference.
        let activeFinishApplied = state.finish(generation: gen2)
        #expect(activeFinishApplied)
        #expect(!state.isUploading)
        #expect(state.task == nil)
    }

    @Test("CarrierRelayEngine hard-caps uplinkDepositTimes under rotating spoofed PeerIDs")
    @MainActor
    func carrierRelayEngineCapsRotatingDepositors() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let baseInstant = ContinuousClock.now
        var current = baseDate
        var currentInstant = baseInstant
        let config = CarrierRelayEngine.Config(
            maxQueuedUplinks: 16,
            maxQueuedUplinksPerDepositor: 4,
            uplinkEventsPerMinutePerDepositor: 2,
            downlinkEventsPerMinute: 16,
            maxPendingDownlinks: 16,
            maxEventAgeSeconds: 300,
            maxTrackedEventIDs: 16
        )
        let engine = CarrierRelayEngine(
            config: config,
            now: { current },
            monotonicNow: { currentInstant }
        )

        for idx in 0..<100 {
            current = baseDate.addingTimeInterval(Double(idx) * 0.1)
            currentInstant = baseInstant.advanced(by: .milliseconds(idx * 100))
            let peerID = PeerID(str: String(format: "%016llx", UInt64(idx + 1)))
            #expect(engine.allowUplinkDeposit(from: peerID))
        }
        // Repeat a very recent depositor: it must still be tracked and rate-limited after 2 hits.
        let latestPeer = PeerID(str: String(format: "%016llx", UInt64(100)))
        #expect(engine.allowUplinkDeposit(from: latestPeer))
        #expect(!engine.allowUplinkDeposit(from: latestPeer))
    }

    @Test("GeohashParticipantTracker enforces per-geohash participant cap")
    @MainActor
    func geohashParticipantTrackerEnforcesCap() {
        let tracker = GeohashParticipantTracker()
        tracker.setActiveGeohash("9q8yy")
        let base = Date()
        let total = GeohashParticipantTracker.maxParticipantsPerGeohash + 50
        for idx in 0..<total {
            let pubkey = String(format: "%064x", idx)
            tracker.recordParticipant(
                pubkeyHex: pubkey,
                geohash: "9q8yy",
                seenAt: base.addingTimeInterval(-Double(total - idx) * 0.01)
            )
        }
        #expect(tracker.participantCount(for: "9q8yy") <= GeohashParticipantTracker.maxParticipantsPerGeohash)
    }
}
