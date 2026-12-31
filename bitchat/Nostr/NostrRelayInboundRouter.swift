import CommonCrypto
import Foundation
import Synchronization

/// A single raw socket frame awaiting off-main parse + Schnorr verification.
struct InboundFrame: Sendable {
    let message: URLSessionWebSocketTask.Message

    var estimatedByteCount: Int {
        switch message {
        case .string(let text):
            return text.utf8.count
        case .data(let data):
            return data.count
        @unknown default:
            return 0
        }
    }
}

/// Bounded per-relay frame queue enforcing both frame-count and total-byte caps
/// with newest-wins shedding so a flooding relay cannot accumulate 100+ MiB in RAM.
private final class BoundedRelayFrameQueue: Sendable {
    private struct State: Sendable {
        var entries: [(frame: InboundFrame, bytes: Int)?] = []
        var head = 0
        var bufferedBytes = 0
        var isFinished = false
        var waiter: CheckedContinuation<InboundFrame?, Never>?

        mutating func popNextEntryNoCompact() -> InboundFrame? {
            guard head < entries.count else { return nil }
            let item = entries[head]
            entries[head] = nil
            head += 1
            if let item {
                bufferedBytes -= item.bytes
            }
            return item?.frame
        }

        mutating func popNextEntry(maxFrames: Int) -> InboundFrame? {
            let frame = popNextEntryNoCompact()
            if frame != nil {
                compactIfNeeded(maxFrames: maxFrames)
            }
            return frame
        }

        mutating func compactIfNeeded(maxFrames: Int) {
            if head == entries.count {
                entries.removeAll(keepingCapacity: entries.capacity <= maxFrames * 2)
                head = 0
                bufferedBytes = 0
            } else if head > 64 && head * 2 >= entries.count {
                entries.removeFirst(head)
                head = 0
            }
        }
    }

    private let state = Mutex(State())
    private let maxFrames: Int
    private let maxBytes: Int

    init(maxFrames: Int, maxBytes: Int) {
        self.maxFrames = max(1, maxFrames)
        self.maxBytes = max(1, maxBytes)
    }

    func yield(_ frame: InboundFrame, bytes: Int) {
        let waiterToResume: CheckedContinuation<InboundFrame?, Never>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            if let activeWaiter = state.waiter {
                state.waiter = nil
                return activeWaiter
            }
            state.entries.append((frame: frame, bytes: bytes))
            state.bufferedBytes += bytes
            while (state.entries.count - state.head) > maxFrames
                || ((state.entries.count - state.head) > 1 && state.bufferedBytes > maxBytes) {
                if let shed = state.entries[state.head] {
                    state.bufferedBytes -= shed.bytes
                    state.entries[state.head] = nil
                }
                state.head += 1
            }
            state.compactIfNeeded(maxFrames: maxFrames)
            return nil
        }
        waiterToResume?.resume(returning: frame)
    }

    func finish(dropBuffered: Bool = false) {
        let activeWaiter: CheckedContinuation<InboundFrame?, Never>? = state.withLock { state in
            state.isFinished = true
            if dropBuffered {
                state.entries.removeAll(keepingCapacity: false)
                state.head = 0
                state.bufferedBytes = 0
            }
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        activeWaiter?.resume(returning: nil)
    }

    func next() async -> InboundFrame? {
        if let immediate = popBuffered() {
            return immediate
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum Decision {
                    case resume(InboundFrame?)
                    case suspended
                }
                let decision: Decision = state.withLock { state in
                    if let frame = state.popNextEntry(maxFrames: maxFrames) {
                        return .resume(frame)
                    }
                    if state.isFinished || Task.isCancelled {
                        return .resume(nil)
                    }
                    state.waiter = continuation
                    return .suspended
                }
                if case .resume(let value) = decision {
                    continuation.resume(returning: value)
                }
            }
        } onCancel: {
            finish(dropBuffered: true)
        }
    }

    func nextBatch(maxCount: Int = 64) async -> [InboundFrame] {
        let cap = max(1, maxCount)
        if let immediate = popBatch(maxCount: cap) {
            return immediate
        }
        guard let first = await next() else { return [] }
        var batch: [InboundFrame] = [first]
        if cap > 1, let extra = popBatch(maxCount: cap - 1) {
            batch.append(contentsOf: extra)
        }
        return batch
    }

    private func popBatch(maxCount: Int) -> [InboundFrame]? {
        state.withLock { state in
            guard state.head < state.entries.count else { return nil }
            let available = min(maxCount, state.entries.count - state.head)
            var batch: [InboundFrame] = []
            batch.reserveCapacity(available)
            for _ in 0..<available {
                if let frame = state.popNextEntryNoCompact() {
                    batch.append(frame)
                }
            }
            state.compactIfNeeded(maxFrames: maxFrames)
            return batch.isEmpty ? nil : batch
        }
    }

    private func popBuffered() -> InboundFrame? {
        state.withLock { $0.popNextEntry(maxFrames: maxFrames) }
    }
}

/// Lock-guarded registry of per-relay inbound streams.
///
/// The raw WebSocket receive callback is not main-actor isolated, so it needs a
/// `Sendable` path to route a frame to the correct relay's stream without a
/// per-frame hop onto the main actor. Pipeline lifecycle (start/finish) is
/// driven from the main actor; frame delivery (`yield`) can come from any
/// thread. All access is serialized by a single lock — contention is negligible
/// because the guarded critical section is only a dictionary lookup + yield.
final class InboundFrameRouter: @unchecked Sendable {
    /// Cryptographic digest of every NIP-01 event field + sig, computed OFF lock
    /// with byte-exact UTF-8 hashing so NFC/NFD variants or tampered copies never
    /// coalesce and the global router lock only compares 32 bytes.
    struct VerificationFingerprint: Hashable {
        // periphery:ignore - read only via the synthesized Hashable
        let h0: UInt64
        // periphery:ignore - read only via the synthesized Hashable
        let h1: UInt64
        // periphery:ignore - read only via the synthesized Hashable
        let h2: UInt64
        // periphery:ignore - read only via the synthesized Hashable
        let h3: UInt64

        init(event: NostrEvent) {
            var ctx = CC_SHA256_CTX()
            CC_SHA256_Init(&ctx)

            @inline(__always)
            func updateInt(_ value: Int) {
                var v = value.littleEndian
                withUnsafeBytes(of: &v) { _ = CC_SHA256_Update(&ctx, $0.baseAddress, CC_LONG($0.count)) }
            }

            @inline(__always)
            func updateUTF8(_ value: String) {
                var copy = value
                copy.withUTF8 { buf in
                    var len = buf.count.littleEndian
                    withUnsafeBytes(of: &len) { _ = CC_SHA256_Update(&ctx, $0.baseAddress, CC_LONG($0.count)) }
                    if let base = buf.baseAddress, !buf.isEmpty {
                        _ = CC_SHA256_Update(&ctx, base, CC_LONG(buf.count))
                    }
                }
            }

            updateUTF8(event.id)
            updateUTF8(event.pubkey)
            updateInt(event.created_at)
            updateInt(event.kind)
            if let sig = event.sig {
                var flag: UInt8 = 1
                _ = CC_SHA256_Update(&ctx, &flag, 1)
                updateUTF8(sig)
            } else {
                var flag: UInt8 = 0
                _ = CC_SHA256_Update(&ctx, &flag, 1)
            }
            updateUTF8(event.content)
            updateInt(event.tags.count)
            for tag in event.tags {
                updateInt(tag.count)
                for element in tag {
                    updateUTF8(element)
                }
            }

            var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            withUnsafeMutableBytes(of: &digest) { raw in
                _ = CC_SHA256_Final(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), &ctx)
            }
            self.h0 = digest.0
            self.h1 = digest.1
            self.h2 = digest.2
            self.h3 = digest.3
        }
    }

    struct InboundEventKey: Hashable {
        let subscriptionID: String
        let eventID: String

        static func == (lhs: InboundEventKey, rhs: InboundEventKey) -> Bool {
            lhs.subscriptionID == rhs.subscriptionID && lhs.eventID == rhs.eventID
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(subscriptionID)
            hasher.combine(eventID)
        }
    }

    enum PrecheckOutcome {
        case proceed(resetEpoch: UInt64, subscriptionGeneration: UInt64)
        case duplicate(totalDrops: Int, subscriptionDrops: Int)
        case rejectedScopeMismatch
    }

    enum RecordOutcome {
        case recorded
        case staleSubscription
        case duplicate(totalDrops: Int, subscriptionDrops: Int)
    }

    private static let maxBufferedBytesPerRelay = 4 * 1024 * 1024
    private static let maxTrackedDuplicateSubscriptions = 2048

    private let lock = NSLock()
    private var queues: [String: BoundedRelayFrameQueue] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var activeConnections: [String: ObjectIdentifier] = [:]
    private var inFlightVerifications: [VerificationFingerprint: [CheckedContinuation<Bool, Never>]] = [:]

    // Off-main inbound EVENT dedup & per-relay receive accounting.
    // Guarded by `lock` so duplicate fan-in across relays is dropped
    // completely off `@MainActor` with zero main-actor hops.
    private let recentInboundEventKeyLimit = TransportConfig.nostrInboundEventDedupCap
    private let recentInboundEventKeyTrimTarget = TransportConfig.nostrInboundEventDedupTrimTarget
    private var messagesReceivedByRelay: [String: Int] = [:]
    private var recentInboundEventKeys: [InboundEventKey: UInt64] = [:]
    private var recentInboundEventKeyOrder: [(key: InboundEventKey, sequence: UInt64)] = []
    private var nextInboundEventSequence: UInt64 = 0
    private var recentInboundEventKeyHead = 0
    private var recentInboundEventKeysBySubscription: [String: Set<InboundEventKey>] = [:]
    private var subscriptionGenerations: [String: UInt64] = [:]
    private var subscriptionGenerationOrder: [String] = []
    private var subscriptionGenerationHead = 0
    private struct SubscriptionScope {
        let contextKey: String
        let relayURLs: Set<String>
        let allowedAuthors: Set<String>?
        let allowedKinds: Set<Int>?
    }

    /// Off-main mirror of active subscriptions' isolation context, target relay
    /// URLs, and filter author/kind constraints so cross-pool, unsubscribed, or
    /// off-filter `EVENT` frames are rejected BEFORE Schnorr verification and
    /// BEFORE entering `recentInboundEventKeys`.
    private var activeSubscriptionScopes: [String: SubscriptionScope] = [:]
    /// Monotonic epoch bumped on every full reset (e.g. panic wipe) so
    /// in-flight verifications for active subscriptions that were never
    /// unsubscribed (and therefore absent from `subscriptionGenerations`)
    /// are rejected on commit.
    private var resetEpoch: UInt64 = 0
    private var duplicateInboundEventDropCount = 0
    private var duplicateInboundEventDropCountBySubscription: [String: (count: Int, generation: UInt64)] = [:]
    private var duplicateInboundEventDropOrder: [(subscriptionID: String, generation: UInt64)] = []
    private var duplicateInboundEventDropOrderHead = 0
    private var nextDuplicateDropGeneration: UInt64 = 0

    /// Start a relay's stream + consumer if one does not already exist.
    /// Returns true when a new pipeline was created. The bounded
    /// `.bufferingNewest` policy makes a single relay shed its OWN oldest
    /// frames under a flood, never other relays' frames. Buffered memory per
    /// relay is bounded (not eliminated) at the frame cap times the per-frame
    /// byte cap (`maximumMessageSize`) — see TransportConfig.
    func startPipeline(
        for relayUrl: String,
        connectionID: ObjectIdentifier,
        makeConsumer: (AsyncStream<InboundFrame>) -> Task<Void, Never>
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        activeConnections[relayUrl] = connectionID
        if queues[relayUrl] != nil { return false }
        let queue = BoundedRelayFrameQueue(
            maxFrames: TransportConfig.nostrInboundPerRelayBufferCap,
            maxBytes: Self.maxBufferedBytesPerRelay
        )
        let stream = AsyncStream<InboundFrame> {
            await queue.next()
        }
        queues[relayUrl] = queue
        tasks[relayUrl] = makeConsumer(stream)
        return true
    }

    /// Marks `connectionID` as the active socket for `relayUrl` without allocating
    /// a frame queue or spawning an off-main verify task yet. The pipeline starts
    /// lazily once the socket proves connected (pong) or delivers its first frame.
    func registerActiveConnection(_ connectionID: ObjectIdentifier, for relayUrl: String) {
        lock.lock()
        activeConnections[relayUrl] = connectionID
        lock.unlock()
    }

    func hasRunningPipeline(for relayUrl: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return queues[relayUrl] != nil
    }

    /// Batched variant of `startPipeline` that yields up to `maxBatchSize`
    /// already-buffered socket frames per consumer iteration, amortizing
    /// downstream `@MainActor` delivery hops during relay backfill bursts.
    func startBatchedPipeline(
        for relayUrl: String,
        connectionID: ObjectIdentifier,
        maxBatchSize: Int = 64,
        requireRegisteredConnection: Bool = false,
        makeConsumer: (AsyncStream<[InboundFrame]>) -> Task<Void, Never>
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if requireRegisteredConnection {
            guard activeConnections[relayUrl] == connectionID else { return false }
        } else {
            activeConnections[relayUrl] = connectionID
        }
        if queues[relayUrl] != nil { return false }
        let queue = BoundedRelayFrameQueue(
            maxFrames: TransportConfig.nostrInboundPerRelayBufferCap,
            maxBytes: Self.maxBufferedBytesPerRelay
        )
        let stream = AsyncStream<[InboundFrame]> {
            let batch = await queue.nextBatch(maxCount: maxBatchSize)
            return batch.isEmpty ? nil : batch
        }
        queues[relayUrl] = queue
        tasks[relayUrl] = makeConsumer(stream)
        return true
    }

    /// Route a frame to a relay's stream if `connectionID` is still the active
    /// socket for `relayUrl`. Returns whether the caller should re-arm receive.
    @discardableResult
    func yield(_ frame: InboundFrame, to relayUrl: String, from connectionID: ObjectIdentifier) -> Bool {
        let frameBytes = frame.estimatedByteCount
        lock.lock()
        guard activeConnections[relayUrl] == connectionID,
              let queue = queues[relayUrl] else {
            lock.unlock()
            return false
        }
        lock.unlock()
        // Drop frames exceeding the parser's inbound byte cap BEFORE buffering
        // so oversized 256-512 KiB socket frames never sit in per-relay queues.
        guard frameBytes <= TransportConfig.nostrMaxInboundMessageBytes else {
            return true
        }
        queue.yield(frame, bytes: frameBytes)
        return true
    }

    /// Verifies `event.isValidSignature()` while coalescing simultaneous fan-in
    /// deliveries of byte-identical events across multiple relay pipelines.
    func verifySignatureCoalesced(
        _ event: NostrEvent,
        verify: @Sendable (NostrEvent) -> Bool = { $0.isValidSignature() }
    ) async -> Bool {
        let fingerprint = VerificationFingerprint(event: event)
        let isOwner: Bool = {
            lock.lock()
            defer { lock.unlock() }
            if inFlightVerifications[fingerprint] != nil {
                return false
            }
            inFlightVerifications[fingerprint] = []
            return true
        }()

        if isOwner {
            let valid = verify(event)
            let waiters: [CheckedContinuation<Bool, Never>] = {
                lock.lock()
                defer { lock.unlock() }
                return inFlightVerifications.removeValue(forKey: fingerprint) ?? []
            }()
            for waiter in waiters {
                waiter.resume(returning: valid)
            }
            return valid
        }

        return await withCheckedContinuation { continuation in
            lock.lock()
            if var waiters = inFlightVerifications[fingerprint] {
                waiters.append(continuation)
                inFlightVerifications[fingerprint] = waiters
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume(returning: verify(event))
            }
        }
    }

    /// Finish a relay's stream. By default the consumer drains any already-buffered
    /// frames before exiting so in-flight verified events are still delivered;
    /// quarantined relays pass `dropBuffered: true, cancelTask: true` to stop
    /// verifying queued forged frames immediately.
    func finishPipeline(
        for relayUrl: String,
        dropBuffered: Bool = false,
        cancelTask: Bool = false
    ) {
        lock.lock()
        activeConnections.removeValue(forKey: relayUrl)
        let queue = queues.removeValue(forKey: relayUrl)
        let task = tasks.removeValue(forKey: relayUrl)
        lock.unlock()
        queue?.finish(dropBuffered: dropBuffered)
        if cancelTask {
            task?.cancel()
        }
    }

    func finishAll(cancelTasks: Bool = false) {
        lock.lock()
        let allQueues = queues
        let allTasks = tasks
        activeConnections.removeAll()
        queues.removeAll()
        tasks.removeAll()
        lock.unlock()
        for queue in allQueues.values {
            queue.finish(dropBuffered: cancelTasks)
        }
        if cancelTasks {
            for task in allTasks.values {
                task.cancel()
            }
        }
    }

    // MARK: - Off-Main Inbound Event Accounting & Dedup

    /// Registers or updates the expected isolation context and relay URLs for an
    /// active subscription so off-main `precheckInboundEvent` and
    /// `recordVerifiedInboundEvent` reject cross-pool and unsubscribed frames
    /// before signature verification or dedup cache insertion.
    func registerSubscriptionScope(
        subscriptionID: String,
        contextKey: String,
        relayURLs: Set<String>,
        allowedAuthors: Set<String>? = nil,
        allowedKinds: Set<Int>? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        activeSubscriptionScopes[subscriptionID] = SubscriptionScope(
            contextKey: contextKey,
            relayURLs: relayURLs,
            allowedAuthors: allowedAuthors,
            allowedKinds: allowedKinds
        )
    }

    func unregisterSubscriptionScope(subscriptionID: String) {
        lock.lock()
        defer { lock.unlock() }
        activeSubscriptionScopes.removeValue(forKey: subscriptionID)
    }

    /// Off-main first-pass accounting and duplicate lookup (no recording).
    /// Recording only happens after signature verification in
    /// `recordVerifiedInboundEvent`, so a forged-signature copy can never
    /// poison the cache and suppress the genuine event.
    /// When `isolationContextKey` is supplied, validates that `subscriptionID`
    /// is actively registered on that exact isolation pool (and relay URL when
    /// supplied) before running signature verification or touching dedup state.
    func precheckInboundEvent(
        subscriptionID: String,
        eventID: String,
        relayUrl: String,
        isolationContextKey: String? = nil,
        expectedRelayURL: String? = nil,
        eventPubkey: String? = nil,
        eventKind: Int? = nil
    ) -> PrecheckOutcome {
        lock.lock()
        defer { lock.unlock() }
        messagesReceivedByRelay[relayUrl, default: 0] += 1
        if let isolationContextKey {
            guard let scope = activeSubscriptionScopes[subscriptionID],
                  scope.contextKey == isolationContextKey,
                  expectedRelayURL.map({ scope.relayURLs.contains($0) }) ?? true else {
                return .rejectedScopeMismatch
            }
            if let allowedAuthors = scope.allowedAuthors {
                guard let pubkey = eventPubkey?.lowercased(),
                      allowedAuthors.contains(pubkey) else {
                    return .rejectedScopeMismatch
                }
            }
            if let allowedKinds = scope.allowedKinds {
                guard let kind = eventKind,
                      allowedKinds.contains(kind) else {
                    return .rejectedScopeMismatch
                }
            }
        }
        let epoch = resetEpoch
        let generation = subscriptionGenerations[subscriptionID] ?? 0
        guard !eventID.isEmpty else {
            return .proceed(resetEpoch: epoch, subscriptionGeneration: generation)
        }
        let key = InboundEventKey(subscriptionID: subscriptionID, eventID: eventID)
        if recentInboundEventKeys[key] != nil {
            let counts = incrementDuplicateCountsLocked(for: subscriptionID)
            return .duplicate(totalDrops: counts.total, subscriptionDrops: counts.subscription)
        }
        return .proceed(resetEpoch: epoch, subscriptionGeneration: generation)
    }

    /// Off-main authoritative dedup record immediately after Schnorr
    /// verification succeeds. If multiple relays raced through coalesced
    /// verification for the same event, only the winner returns `.recorded`
    /// and hops to `@MainActor`; the losing relays record their duplicate
    /// drop off-main with zero main-actor hops.
    func recordVerifiedInboundEvent(
        subscriptionID: String,
        eventID: String,
        expectedResetEpoch: UInt64,
        expectedGeneration: UInt64,
        isolationContextKey: String? = nil,
        expectedRelayURL: String? = nil,
        eventPubkey: String? = nil,
        eventKind: Int? = nil
    ) -> RecordOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard resetEpoch == expectedResetEpoch,
              (subscriptionGenerations[subscriptionID] ?? 0) == expectedGeneration else {
            return .staleSubscription
        }
        if let isolationContextKey {
            guard let scope = activeSubscriptionScopes[subscriptionID],
                  scope.contextKey == isolationContextKey,
                  expectedRelayURL.map({ scope.relayURLs.contains($0) }) ?? true else {
                return .staleSubscription
            }
            if let allowedAuthors = scope.allowedAuthors {
                guard let pubkey = eventPubkey?.lowercased(),
                      allowedAuthors.contains(pubkey) else {
                    return .staleSubscription
                }
            }
            if let allowedKinds = scope.allowedKinds {
                guard let kind = eventKind,
                      allowedKinds.contains(kind) else {
                    return .staleSubscription
                }
            }
        }
        guard !eventID.isEmpty else {
            return .recorded
        }
        let key = InboundEventKey(subscriptionID: subscriptionID, eventID: eventID)
        if recentInboundEventKeys[key] != nil {
            let counts = incrementDuplicateCountsLocked(for: subscriptionID)
            return .duplicate(totalDrops: counts.total, subscriptionDrops: counts.subscription)
        }
        nextInboundEventSequence &+= 1
        let sequence = nextInboundEventSequence
        recentInboundEventKeys[key] = sequence
        recentInboundEventKeysBySubscription[subscriptionID, default: []].insert(key)
        recentInboundEventKeyOrder.append((key: key, sequence: sequence))
        trimInboundEventCacheIfNeededLocked()
        return .recorded
    }

    /// Clears dedup entries for an unsubscribed ID from the set and the order
    /// list, and bumps its generation so in-flight pre-unsubscribe
    /// verifications cannot poison a future re-subscription with the same ID.
    func removeRecentInboundEvents(forSubscriptionID subscriptionID: String) {
        lock.lock()
        defer { lock.unlock() }
        activeSubscriptionScopes.removeValue(forKey: subscriptionID)
        if subscriptionGenerations[subscriptionID] == nil {
            subscriptionGenerationOrder.append(subscriptionID)
        }
        subscriptionGenerations[subscriptionID, default: 0] &+= 1
        // Cap unbounded growth from ephemeral subscription IDs (e.g. profiles-*)
        // by evicting the oldest inactive generation entries instead of bumping
        // the global `resetEpoch` (which would drop concurrent in-flight DMs on
        // unrelated active subscriptions).
        if subscriptionGenerations.count > 2048 {
            while subscriptionGenerations.count > 1024 && subscriptionGenerationHead < subscriptionGenerationOrder.count {
                let candidate = subscriptionGenerationOrder[subscriptionGenerationHead]
                subscriptionGenerationHead += 1
                if candidate != subscriptionID && recentInboundEventKeysBySubscription[candidate] == nil {
                    subscriptionGenerations.removeValue(forKey: candidate)
                }
            }
            if subscriptionGenerationHead > 512 && subscriptionGenerationHead * 2 >= subscriptionGenerationOrder.count {
                subscriptionGenerationOrder = Array(subscriptionGenerationOrder[subscriptionGenerationHead...])
                subscriptionGenerationHead = 0
            }
        }
        duplicateInboundEventDropCountBySubscription.removeValue(forKey: subscriptionID)
        guard let removedKeys = recentInboundEventKeysBySubscription.removeValue(forKey: subscriptionID) else {
            return
        }
        for key in removedKeys {
            recentInboundEventKeys.removeValue(forKey: key)
        }
        // Entries in `recentInboundEventKeyOrder` carry monotonic sequences, so
        // removed keys become O(1) lazy tombstones without scanning the ring
        // under lock; re-inserting the same key gets a newer sequence and can
        // never be prematurely trimmed by a stale order entry.
    }

    func currentResetEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return resetEpoch
    }

    func resetInboundTracking(clearReceivedCounts: Bool) {
        lock.lock()
        defer { lock.unlock() }
        resetEpoch &+= 1
        recentInboundEventKeys.removeAll()
        recentInboundEventKeyOrder.removeAll()
        recentInboundEventKeyHead = 0
        recentInboundEventKeysBySubscription.removeAll()
        subscriptionGenerations.removeAll(keepingCapacity: false)
        subscriptionGenerationOrder.removeAll(keepingCapacity: false)
        subscriptionGenerationHead = 0
        activeSubscriptionScopes.removeAll(keepingCapacity: false)
        duplicateInboundEventDropCount = 0
        duplicateInboundEventDropCountBySubscription.removeAll()
        duplicateInboundEventDropOrder.removeAll(keepingCapacity: false)
        duplicateInboundEventDropOrderHead = 0
        if clearReceivedCounts {
            messagesReceivedByRelay.removeAll()
        }
    }

    func dropRelayReceivedCounts(for urls: Set<String>) {
        guard !urls.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for url in urls {
            messagesReceivedByRelay.removeValue(forKey: url)
        }
    }

    func receivedCountsSnapshot() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return messagesReceivedByRelay
    }

    #if DEBUG
    var totalDuplicateInboundEventDropCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return duplicateInboundEventDropCount
    }

    func duplicateInboundEventDropCount(forSubscriptionID subscriptionID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return duplicateInboundEventDropCountBySubscription[subscriptionID]?.count ?? 0
    }
    #endif

    private func incrementDuplicateCountsLocked(for subscriptionID: String) -> (total: Int, subscription: Int) {
        duplicateInboundEventDropCount += 1
        if var existing = duplicateInboundEventDropCountBySubscription[subscriptionID] {
            existing.count += 1
            duplicateInboundEventDropCountBySubscription[subscriptionID] = existing
            return (duplicateInboundEventDropCount, existing.count)
        }
        while duplicateInboundEventDropCountBySubscription.count >= Self.maxTrackedDuplicateSubscriptions,
              duplicateInboundEventDropOrderHead < duplicateInboundEventDropOrder.count {
            let oldest = duplicateInboundEventDropOrder[duplicateInboundEventDropOrderHead]
            duplicateInboundEventDropOrderHead += 1
            if duplicateInboundEventDropCountBySubscription[oldest.subscriptionID]?.generation == oldest.generation {
                duplicateInboundEventDropCountBySubscription.removeValue(forKey: oldest.subscriptionID)
            }
        }
        compactDuplicateDropOrderIfNeededLocked()
        nextDuplicateDropGeneration &+= 1
        let generation = nextDuplicateDropGeneration
        duplicateInboundEventDropCountBySubscription[subscriptionID] = (count: 1, generation: generation)
        duplicateInboundEventDropOrder.append((subscriptionID: subscriptionID, generation: generation))
        return (duplicateInboundEventDropCount, 1)
    }

    private func compactDuplicateDropOrderIfNeededLocked() {
        let shouldCompact = (duplicateInboundEventDropOrderHead >= 512
            && duplicateInboundEventDropOrderHead * 2 >= duplicateInboundEventDropOrder.count)
            || duplicateInboundEventDropOrder.count > Self.maxTrackedDuplicateSubscriptions * 2
        guard shouldCompact else { return }
        var compacted: [(subscriptionID: String, generation: UInt64)] = []
        compacted.reserveCapacity(duplicateInboundEventDropCountBySubscription.count)
        for idx in duplicateInboundEventDropOrderHead..<duplicateInboundEventDropOrder.count {
            let entry = duplicateInboundEventDropOrder[idx]
            if duplicateInboundEventDropCountBySubscription[entry.subscriptionID]?.generation == entry.generation {
                compacted.append(entry)
            }
        }
        duplicateInboundEventDropOrder = compacted
        duplicateInboundEventDropOrderHead = 0
    }

    private func trimInboundEventCacheIfNeededLocked() {
        while recentInboundEventKeys.count > recentInboundEventKeyLimit,
              recentInboundEventKeyHead < recentInboundEventKeyOrder.count {
            while recentInboundEventKeys.count > recentInboundEventKeyTrimTarget,
                  recentInboundEventKeyHead < recentInboundEventKeyOrder.count {
                let oldest = recentInboundEventKeyOrder[recentInboundEventKeyHead]
                recentInboundEventKeyHead += 1
                guard recentInboundEventKeys[oldest.key] == oldest.sequence else {
                    continue
                }
                recentInboundEventKeys.removeValue(forKey: oldest.key)
                recentInboundEventKeysBySubscription[oldest.key.subscriptionID]?.remove(oldest.key)
                if recentInboundEventKeysBySubscription[oldest.key.subscriptionID]?.isEmpty == true {
                    recentInboundEventKeysBySubscription.removeValue(forKey: oldest.key.subscriptionID)
                    if duplicateInboundEventDropCountBySubscription.count > Self.maxTrackedDuplicateSubscriptions / 2 {
                        duplicateInboundEventDropCountBySubscription.removeValue(forKey: oldest.key.subscriptionID)
                    }
                }
            }
            break
        }

        // Compact the order ring periodically so tombstones and consumed heads
        // never grow unbounded.
        let compactThreshold = max(recentInboundEventKeyTrimTarget, recentInboundEventKeyLimit)
        if recentInboundEventKeyHead >= compactThreshold
            || recentInboundEventKeyOrder.count > recentInboundEventKeyLimit * 2 {
            var compacted: [(key: InboundEventKey, sequence: UInt64)] = []
            compacted.reserveCapacity(recentInboundEventKeys.count)
            for idx in recentInboundEventKeyHead..<recentInboundEventKeyOrder.count {
                let candidate = recentInboundEventKeyOrder[idx]
                if recentInboundEventKeys[candidate.key] == candidate.sequence {
                    compacted.append(candidate)
                }
            }
            recentInboundEventKeyOrder = compacted
            recentInboundEventKeyHead = 0
        }
    }
}

enum ParsedInbound {
    case event(subId: String, event: NostrEvent)
    case ok(eventId: String, success: Bool, reason: String)
    case eose(subscriptionId: String)

    init?(_ message: URLSessionWebSocketTask.Message) {
        guard let data = message.dataWithinInboundLimit,
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
              array.count >= 2,
              let type = array[0] as? String else {
            return nil
        }

        switch type {
        case "EVENT":
            if array.count >= 3,
               let subId = array[1] as? String,
               let eventDict = array[2] as? [String: Any],
               let event = try? NostrEvent(from: eventDict) {
                self = .event(subId: subId, event: event)
                return
            }
            return nil
        case "EOSE":
            if let subId = array[1] as? String {
                self = .eose(subscriptionId: subId)
                return
            }
            return nil
        case "OK":
            if array.count >= 3,
               let eventId = array[1] as? String,
               let success = array[2] as? Bool {
                let reason = array.count >= 4 ? (array[3] as? String ?? "no reason given") : "no reason given"
                self = .ok(eventId: eventId, success: success, reason: reason)
                return
            }
            return nil
        default:
            return nil
        }
    }
}

private extension URLSessionWebSocketTask.Message {
    /// Prefer rejecting oversized frames before UTF-8/Data materialization
    /// where we can (string length), and always before JSON parse.
    var dataWithinInboundLimit: Data? {
        let maxBytes = TransportConfig.nostrMaxInboundMessageBytes
        switch self {
        case .string(let text):
            guard text.utf8.count <= maxBytes else { return nil }
            return text.data(using: .utf8)
        case .data(let data):
            guard data.count <= maxBytes else { return nil }
            return data
        @unknown default:
            return nil
        }
    }
}
