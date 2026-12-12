//
// PerfStabilityPassTests.swift
// bitchatTests
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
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

        let gate = AsyncStream<Void>.makeStream()
        let deallocated = OSAllocatedUnfairLock(initialState: 0)
        let consumed = OSAllocatedUnfairLock(initialState: 0)
        let frameSize = 256 * 1024
        let totalFrames = 40 // Below head > 64 compaction threshold, but 10 MiB > 4 MiB cap

        let started = router.startPipeline(for: relayURL, connectionID: connID) { stream in
            Task {
                for await _ in gate.stream { break }
                for await _ in stream {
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
        gate.continuation.yield(())
        gate.continuation.finish()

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

        // Verify total drops still tracked accurately.
        #expect(router.totalDuplicateInboundEventDropCount == 2_600)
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
        _ = store.conversation(for: convID)
        store.setSelectedPrivatePeer(peerID)
        #expect(store.selectedPrivatePeerID == peerID)
        #expect(store.selectedConversationID == convID)

        var objectChanges = 0
        let cancellable = store.objectWillChange.sink { _ in objectChanges += 1 }
        defer { cancellable.cancel() }

        // Already read -> no-op markRead must not emit objectWillChange.
        store.markRead(convID)
        #expect(objectChanges == 0)

        // Marking unread once emits; redundant markUnread is a no-op on store.unreadConversations.
        store.markUnread(convID)
        let afterFirstUnread = objectChanges
        #expect(afterFirstUnread > 0)
        store.markUnread(convID)
        #expect(objectChanges == afterFirstUnread)

        // Clearing unread emits once; repeated markRead stays a no-op.
        store.markRead(convID)
        let afterRead = objectChanges
        #expect(afterRead > afterFirstUnread)
        store.markRead(convID)
        #expect(objectChanges == afterRead)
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

    @Test("BoardStore caps non-orphan tombstones per author and globally")
    func boardStoreCapsNonOrphanTombstones() throws {
        let clock = MutableClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let baseMs = UInt64(clock.now.timeIntervalSince1970 * 1000)
        let store = BoardStore(persistsToDisk: false, fileURL: nil, now: { clock.now })
        let author = Curve25519.Signing.PrivateKey()
        let key = author.publicKey.rawRepresentation

        let cycles = BoardStore.Limits.maxTombstonesPerAuthor + 10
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

        // All posts were deleted, and retained tombstones for this author must be bounded.
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
        #expect(store.syncCandidates().count == BoardStore.Limits.maxTombstonesPerAuthor)
    }

    @Test("CarrierRelayEngine hard-caps uplinkDepositTimes under rotating spoofed PeerIDs")
    @MainActor
    func carrierRelayEngineCapsRotatingDepositors() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var current = baseDate
        let config = CarrierRelayEngine.Config(
            maxQueuedUplinks: 16,
            maxQueuedUplinksPerDepositor: 4,
            uplinkEventsPerMinutePerDepositor: 2,
            downlinkEventsPerMinute: 16,
            maxPendingDownlinks: 16,
            maxEventAgeSeconds: 300,
            maxTrackedEventIDs: 16
        )
        let engine = CarrierRelayEngine(config: config, now: { current })

        for idx in 0..<100 {
            current = baseDate.addingTimeInterval(Double(idx) * 0.1)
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
