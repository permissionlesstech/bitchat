//
// PublicMessagePipelineTests.swift
// bitchatTests
//
// Tests for PublicMessagePipeline batching, content dedup, and per-message
// conversation routing. Ordering and ID dedup live in the ConversationStore
// the flush commits into (the old late-insert threshold is gone; see
// ConversationStoreTests for ordered-insert coverage).
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

@MainActor
private final class TestPipelineDelegate: PublicMessagePipelineDelegate {
    private let dedupService = MessageDeduplicationService()
    /// Commits in arrival-at-commit order, per conversation.
    private(set) var committed: [(message: BitchatMessage, conversationID: ConversationID)] = []
    /// Message IDs the commit rejects (simulates the store's ID dedup).
    var rejectedMessageIDs: Set<String> = []
    private(set) var recordedContentKeys: [String] = []

    func messages(in conversationID: ConversationID) -> [BitchatMessage] {
        committed.filter { $0.conversationID == conversationID }.map(\.message)
    }

    func pipeline(_: PublicMessagePipeline, normalizeContent content: String) -> String {
        dedupService.normalizedContentKey(content)
    }

    func pipeline(_: PublicMessagePipeline, contentTimestampForKey key: String) -> Date? {
        dedupService.contentTimestamp(forKey: key)
    }

    func pipeline(_: PublicMessagePipeline, recordContentKey key: String, timestamp: Date) {
        dedupService.recordContentKey(key, timestamp: timestamp)
        recordedContentKeys.append(key)
    }

    func pipeline(_: PublicMessagePipeline, commit message: BitchatMessage, to conversationID: ConversationID) -> Bool {
        guard !rejectedMessageIDs.contains(message.id) else { return false }
        committed.append((message, conversationID))
        return true
    }

    func pipelinePrewarmMessage(_: PublicMessagePipeline, message: BitchatMessage) {}
}

@MainActor
private func makeMessage(
    id: String,
    sender: String = "A",
    content: String,
    timestamp: Date
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: sender,
        content: content,
        timestamp: timestamp,
        isRelay: false
    )
}

struct PublicMessagePipelineTests {

    @Test @MainActor
    func flush_commitsInTimestampOrder() async {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        let earlier = Date().addingTimeInterval(-10)
        let later = Date()

        pipeline.enqueue(makeMessage(id: "a", content: "Later", timestamp: later), to: .mesh)
        pipeline.enqueue(makeMessage(id: "b", content: "Earlier", timestamp: earlier), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).map { $0.id } == ["b", "a"])
    }

    @Test @MainActor
    func flush_deduplicatesByContentWithinWindow() async {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        let now = Date()
        pipeline.enqueue(makeMessage(id: "a", content: "Same", timestamp: now), to: .mesh)
        pipeline.enqueue(makeMessage(id: "b", content: "Same", timestamp: now.addingTimeInterval(0.2)), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).count == 1)
        #expect(delegate.messages(in: .mesh).first?.content == "Same")
    }

    @Test @MainActor
    func flush_routesEachMessageToItsConversation() async {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        let base = Date()
        pipeline.enqueue(makeMessage(id: "mesh-1", content: "mesh hello", timestamp: base), to: .mesh)
        // A channel switch mid-batch must not misroute already-buffered messages.
        pipeline.enqueue(makeMessage(id: "geo-1", content: "geo hello", timestamp: base.addingTimeInterval(1)), to: .geohash("u4pruydq"))
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).map { $0.id } == ["mesh-1"])
        #expect(delegate.messages(in: .geohash("u4pruydq")).map { $0.id } == ["geo-1"])
    }

    @Test @MainActor
    func flush_rejectedCommitDoesNotRecordContentKey() async {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate
        delegate.rejectedMessageIDs = ["dup"]

        pipeline.enqueue(makeMessage(id: "dup", content: "already stored", timestamp: Date()), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).isEmpty)
        #expect(delegate.recordedContentKeys.isEmpty)
    }

    @Test @MainActor
    func removeMessage_discardsBridgeAliasBeforeBatchFlush() {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        pipeline.enqueue(makeMessage(id: "bridge-event", content: "same radio payload", timestamp: Date()), to: .mesh)
        pipeline.removeMessage(withID: "bridge-event")
        pipeline.flushIfNeeded()

        #expect(delegate.committed.isEmpty)
        #expect(delegate.recordedContentKeys.isEmpty)
    }

    @Test @MainActor
    func flush_allowsRapidReactionTogglesAcrossDistinctIDsWithinDedupWindow() {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        let now = Date()
        let reaction = "[react:7831339C:👍]"
        pipeline.enqueue(makeMessage(id: "react-on", content: reaction, timestamp: now), to: .mesh)
        pipeline.enqueue(makeMessage(id: "react-off", content: reaction, timestamp: now.addingTimeInterval(0.2)), to: .mesh)
        pipeline.enqueue(makeMessage(id: "react-on", content: reaction, timestamp: now.addingTimeInterval(0.3)), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).map(\.id) == ["react-on", "react-off"])
        #expect(delegate.recordedContentKeys.isEmpty)

        // Trailing-text reaction spoofs still undergo content-window dedup.
        let spoof = "[react:7831339C:👍] free widgets"
        pipeline.enqueue(makeMessage(id: "spoof-1", content: spoof, timestamp: now), to: .mesh)
        pipeline.enqueue(makeMessage(id: "spoof-2", content: spoof, timestamp: now.addingTimeInterval(0.2)), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).map(\.id) == ["react-on", "react-off", "spoof-1"])
    }

    @Test @MainActor
    func flush_deduplicatesReactionPayloadsFromSystemSender() {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        let now = Date()
        let reaction = "[react:7831339C:👍]"
        pipeline.enqueue(makeMessage(id: "sys-1", sender: "system", content: reaction, timestamp: now), to: .mesh)
        pipeline.enqueue(makeMessage(id: "sys-2", sender: "system", content: reaction, timestamp: now.addingTimeInterval(0.2)), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).map(\.id) == ["sys-1"])
        #expect(delegate.recordedContentKeys.count == 1)
    }

    @Test
    func mainThreadDeinit_dispatchesOffMainTeardownOntoMainThread() async {
        final class ThreadProbe: @unchecked Sendable {
            let lock = NSLock()
            var ranOnMainThread: Bool?
            var callbackThreadID: UInt64 = 0
            var runCount = 0
        }

        let probe = ThreadProbe()
        let (calledOffMain, callerThreadID) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                var tid: UInt64 = 0
                pthread_threadid_np(nil, &tid)
                MainThreadDeinit.perform(with: probe) { target in
                    var callbackTID: UInt64 = 0
                    pthread_threadid_np(nil, &callbackTID)
                    target.lock.withLock {
                        target.ranOnMainThread = Thread.isMainThread
                        target.callbackThreadID = callbackTID
                        target.runCount += 1
                    }
                }
                continuation.resume(returning: (offMain, tid))
            }
        }
        #expect(calledOffMain)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        let (ranOnMain, callbackTID, count) = probe.lock.withLock {
            (probe.ranOnMainThread, probe.callbackThreadID, probe.runCount)
        }
        #expect(ranOnMain == true)
        #expect(callbackTID != 0)
        #expect(callbackTID != callerThreadID)
        #expect(count == 1)
    }

    @Test @MainActor
    func mainThreadDeinit_invalidatesMainRunLoopTimerOnMainThreadWhenCalledOffMain() async {
        final class TimerTransfer: @unchecked Sendable {
            let timer: Timer
            init(_ timer: Timer) { self.timer = timer }
        }

        let timer = Timer(timeInterval: 60, repeats: true) { _ in }
        RunLoop.main.add(timer, forMode: .common)
        #expect(timer.isValid)

        let transfer = TimerTransfer(timer)
        let calledOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                MainThreadDeinit.invalidate(transfer.timer)
                continuation.resume(returning: offMain)
            }
        }
        #expect(calledOffMain)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        #expect(!timer.isValid)
    }

    @Test @MainActor
    func offMainDeallocation_invalidatesScheduledTimerSafelyOnMainThread() async {
        final class ReleaseBox<Value>: @unchecked Sendable {
            var value: Value?
            init(_ value: Value) { self.value = value }
        }

        let delegate = TestPipelineDelegate()
        let (box, isDeallocated): (ReleaseBox<PublicMessagePipeline>, () -> Bool) = {
            let pipeline = PublicMessagePipeline(baseFlushInterval: 60)
            pipeline.delegate = delegate
            pipeline.enqueue(makeMessage(id: "off-main-1", content: "buffered", timestamp: Date()), to: .mesh)
            return (ReleaseBox(pipeline), { [weak pipeline] in pipeline == nil })
        }()

        let releasedOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                box.value = nil
                continuation.resume(returning: offMain)
            }
        }
        #expect(releasedOffMain)
        #expect(isDeallocated())

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        #expect(delegate.committed.isEmpty)
    }

    @Test @MainActor
    func offMainDeallocation_globeFrameClockAndCameraScannerCoordinatorAreSafe() async {
        final class ReleaseBox<Value>: @unchecked Sendable {
            var value: Value?
            init(_ value: Value) { self.value = value }
        }

        let (clockBox, clockDeallocated): (ReleaseBox<GlobeFrameClock>, () -> Bool) = {
            let clock = GlobeFrameClock { _ in }
            clock.start()
            return (ReleaseBox(clock), { [weak clock] in clock == nil })
        }()

        let (scannerBox, scannerDeallocated): (ReleaseBox<CameraScannerCoordinator>, () -> Bool) = {
            let scanner = CameraScannerCoordinator()
            scanner.setActive(false)
            return (ReleaseBox(scanner), { [weak scanner] in scanner == nil })
        }()

        let releasedOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                clockBox.value = nil
                scannerBox.value = nil
                continuation.resume(returning: offMain)
            }
        }
        #expect(releasedOffMain)
        #expect(clockDeallocated())
        #expect(scannerDeallocated())

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    @Test @MainActor
    func flush_allowsSameSenderDistinctRepliesToLongNicknameWithinDedupWindow() {
        let pipeline = PublicMessagePipeline()
        let delegate = TestPipelineDelegate()
        pipeline.delegate = delegate

        let longNick = String(repeating: "a", count: TransportConfig.contentKeyPrefixLength + 20)
        let now = Date()
        let first = "> @\(longNick): original message\nFirst reply"
        let second = "> @\(longNick): original message\nSecond reply"
        let duplicate = "> @\(longNick.uppercased()):   original   message\n  first   reply  "

        pipeline.enqueue(makeMessage(id: "r1", content: first, timestamp: now), to: .mesh)
        pipeline.enqueue(makeMessage(id: "r2", content: second, timestamp: now.addingTimeInterval(0.2)), to: .mesh)
        pipeline.flushIfNeeded()

        pipeline.enqueue(makeMessage(id: "r1-dup", content: duplicate, timestamp: now.addingTimeInterval(0.4)), to: .mesh)
        pipeline.flushIfNeeded()

        #expect(delegate.messages(in: .mesh).map(\.id) == ["r1", "r2"])
    }
}
