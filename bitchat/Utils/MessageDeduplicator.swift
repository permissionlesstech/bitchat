import CoreFoundation
import Foundation
import os

// MARK: - Message Deduplicator (shared)

/// Thread-safe deduplicator with bounded eviction and time-based expiry.
/// Used for both message ID deduplication (network layer) and content key deduplication (UI layer).
final class MessageDeduplicator {
    private let cacheLock: OSAllocatedUnfairLock<BoundedCache<String, Void>>

    /// Initialize with default config from TransportConfig
    convenience init() {
        self.init(
            maxAge: TransportConfig.messageDedupMaxAgeSeconds,
            maxCount: TransportConfig.messageDedupMaxCount
        )
    }

    /// Initialize with custom config for content deduplication
    init(maxAge: TimeInterval, maxCount: Int) {
        self.cacheLock = OSAllocatedUnfairLock(
            initialState: BoundedCache(capacity: max(1, maxCount), ttl: maxAge)
        )
    }

    /// Check if message is duplicate and add if not.
    /// - Parameter id: The message identifier to check.
    /// - Returns: `true` if the message was already seen, `false` otherwise.
    func isDuplicate(_ id: String) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return cacheLock.withLock { cache in
            cache.containsOrInsert(id, value: (), nowSeconds: now)
        }
    }

    /// Add an ID without checking (for announce-back tracking)
    func markProcessed(_ id: String) {
        let now = CFAbsoluteTimeGetCurrent()
        cacheLock.withLock { cache in
            _ = cache.containsOrInsert(id, value: (), nowSeconds: now)
        }
    }

    /// Check if ID exists without adding
    func contains(_ id: String) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return cacheLock.withLock { cache in
            cache.contains(id, nowSeconds: now)
        }
    }

    /// Clear all entries
    func reset() {
        cacheLock.withLock { cache in
            cache.removeAll(keepingCapacity: true)
        }
    }

    /// Periodic cleanup of expired entries and memory optimization.
    func cleanup() {
        let now = CFAbsoluteTimeGetCurrent()
        cacheLock.withLock { cache in
            cache.pruneExpiredFast(nowSeconds: now)
            cache.shrinkIfOversized()
        }
    }
}
