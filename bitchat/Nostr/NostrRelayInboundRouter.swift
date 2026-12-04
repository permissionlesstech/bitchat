import CommonCrypto
import Foundation

/// A single raw socket frame awaiting off-main parse + Schnorr verification.
struct InboundFrame: Sendable {
    let message: URLSessionWebSocketTask.Message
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
    }

    enum RecordOutcome {
        case recorded
        case staleSubscription
        case duplicate(totalDrops: Int, subscriptionDrops: Int)
    }

    private let lock = NSLock()
    private var continuations: [String: AsyncStream<InboundFrame>.Continuation] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var activeConnections: [String: ObjectIdentifier] = [:]
    private var inFlightVerifications: [VerificationFingerprint: [CheckedContinuation<Bool, Never>]] = [:]

    // Off-main inbound EVENT dedup & per-relay receive accounting.
    // Guarded by `lock` so duplicate fan-in across relays is dropped
    // completely off `@MainActor` with zero main-actor hops.
    private let recentInboundEventKeyLimit = TransportConfig.nostrInboundEventDedupCap
    private let recentInboundEventKeyTrimTarget = TransportConfig.nostrInboundEventDedupTrimTarget
    private var messagesReceivedByRelay: [String: Int] = [:]
    private var recentInboundEventKeys = Set<InboundEventKey>()
    private var recentInboundEventKeyOrder: [InboundEventKey] = []
    private var recentInboundEventKeyHead = 0
    private var recentInboundEventKeysBySubscription: [String: Set<InboundEventKey>] = [:]
    private var subscriptionGenerations: [String: UInt64] = [:]
    private var subscriptionGenerationOrder: [String] = []
    private var subscriptionGenerationHead = 0
    /// Monotonic epoch bumped on every full reset (e.g. panic wipe) so
    /// in-flight verifications for active subscriptions that were never
    /// unsubscribed (and therefore absent from `subscriptionGenerations`)
    /// are rejected on commit.
    private var resetEpoch: UInt64 = 0
    private var duplicateInboundEventDropCount = 0
    private var duplicateInboundEventDropCountBySubscription: [String: Int] = [:]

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
        if continuations[relayUrl] != nil { return false }
        let (stream, continuation) = AsyncStream<InboundFrame>.makeStream(
            bufferingPolicy: .bufferingNewest(TransportConfig.nostrInboundPerRelayBufferCap)
        )
        continuations[relayUrl] = continuation
        tasks[relayUrl] = makeConsumer(stream)
        return true
    }

    /// Route a frame to a relay's stream if `connectionID` is still the active
    /// socket for `relayUrl`. Returns whether the caller should re-arm receive.
    @discardableResult
    func yield(_ frame: InboundFrame, to relayUrl: String, from connectionID: ObjectIdentifier) -> Bool {
        lock.lock()
        guard activeConnections[relayUrl] == connectionID,
              let continuation = continuations[relayUrl] else {
            lock.unlock()
            return false
        }
        lock.unlock()
        continuation.yield(frame)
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

    /// Finish a relay's stream. The consumer drains any already-buffered frames
    /// before exiting, so in-flight verified events are still delivered.
    func finishPipeline(for relayUrl: String) {
        lock.lock()
        activeConnections.removeValue(forKey: relayUrl)
        let continuation = continuations.removeValue(forKey: relayUrl)
        tasks.removeValue(forKey: relayUrl)
        lock.unlock()
        continuation?.finish()
    }

    func finishAll(cancelTasks: Bool = false) {
        lock.lock()
        let allContinuations = continuations
        let allTasks = tasks
        activeConnections.removeAll()
        continuations.removeAll()
        tasks.removeAll()
        lock.unlock()
        for continuation in allContinuations.values {
            continuation.finish()
        }
        if cancelTasks {
            for task in allTasks.values {
                task.cancel()
            }
        }
    }

    // MARK: - Off-Main Inbound Event Accounting & Dedup

    /// Off-main first-pass accounting and duplicate lookup (no recording).
    /// Recording only happens after signature verification in
    /// `recordVerifiedInboundEvent`, so a forged-signature copy can never
    /// poison the cache and suppress the genuine event.
    func precheckInboundEvent(
        subscriptionID: String,
        eventID: String,
        relayUrl: String
    ) -> PrecheckOutcome {
        lock.lock()
        defer { lock.unlock() }
        messagesReceivedByRelay[relayUrl, default: 0] += 1
        let epoch = resetEpoch
        let generation = subscriptionGenerations[subscriptionID] ?? 0
        guard !eventID.isEmpty else {
            return .proceed(resetEpoch: epoch, subscriptionGeneration: generation)
        }
        let key = InboundEventKey(subscriptionID: subscriptionID, eventID: eventID)
        if recentInboundEventKeys.contains(key) {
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
        expectedGeneration: UInt64
    ) -> RecordOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard resetEpoch == expectedResetEpoch,
              (subscriptionGenerations[subscriptionID] ?? 0) == expectedGeneration else {
            return .staleSubscription
        }
        guard !eventID.isEmpty else {
            return .recorded
        }
        let key = InboundEventKey(subscriptionID: subscriptionID, eventID: eventID)
        guard recentInboundEventKeys.insert(key).inserted else {
            let counts = incrementDuplicateCountsLocked(for: subscriptionID)
            return .duplicate(totalDrops: counts.total, subscriptionDrops: counts.subscription)
        }
        recentInboundEventKeysBySubscription[subscriptionID, default: []].insert(key)
        recentInboundEventKeyOrder.append(key)
        trimInboundEventCacheIfNeededLocked()
        return .recorded
    }

    /// Clears dedup entries for an unsubscribed ID from the set and the order
    /// list, and bumps its generation so in-flight pre-unsubscribe
    /// verifications cannot poison a future re-subscription with the same ID.
    func removeRecentInboundEvents(forSubscriptionID subscriptionID: String) {
        lock.lock()
        defer { lock.unlock() }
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
            recentInboundEventKeys.remove(key)
        }
        // If this ID records the same event again, a stale order entry would
        // later trim the new key early.
        recentInboundEventKeyOrder = recentInboundEventKeyOrder[recentInboundEventKeyHead...]
            .filter { !removedKeys.contains($0) }
        recentInboundEventKeyHead = 0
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
        duplicateInboundEventDropCount = 0
        duplicateInboundEventDropCountBySubscription.removeAll()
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
        return duplicateInboundEventDropCountBySubscription[subscriptionID] ?? 0
    }
    #endif

    private func incrementDuplicateCountsLocked(for subscriptionID: String) -> (total: Int, subscription: Int) {
        duplicateInboundEventDropCount += 1
        let subscriptionCount = (duplicateInboundEventDropCountBySubscription[subscriptionID] ?? 0) + 1
        duplicateInboundEventDropCountBySubscription[subscriptionID] = subscriptionCount
        return (duplicateInboundEventDropCount, subscriptionCount)
    }

    private func trimInboundEventCacheIfNeededLocked() {
        while recentInboundEventKeys.count > recentInboundEventKeyLimit,
              recentInboundEventKeyHead < recentInboundEventKeyOrder.count {
            while recentInboundEventKeys.count > recentInboundEventKeyTrimTarget,
                  recentInboundEventKeyHead < recentInboundEventKeyOrder.count {
                let oldest = recentInboundEventKeyOrder[recentInboundEventKeyHead]
                recentInboundEventKeyHead += 1
                if recentInboundEventKeys.remove(oldest) != nil {
                    recentInboundEventKeysBySubscription[oldest.subscriptionID]?.remove(oldest)
                    if recentInboundEventKeysBySubscription[oldest.subscriptionID]?.isEmpty == true {
                        recentInboundEventKeysBySubscription.removeValue(forKey: oldest.subscriptionID)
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
            var compacted: [InboundEventKey] = []
            compacted.reserveCapacity(recentInboundEventKeys.count)
            for idx in recentInboundEventKeyHead..<recentInboundEventKeyOrder.count {
                let candidate = recentInboundEventKeyOrder[idx]
                if recentInboundEventKeys.contains(candidate) {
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
