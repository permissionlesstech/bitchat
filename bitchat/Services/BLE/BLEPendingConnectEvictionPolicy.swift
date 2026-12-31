import Foundation

/// Decides which pending central-role connect to cancel when a slot is needed.
///
/// Only speculative background pending connects (armed or restored) qualify.
/// A live connect attempt never does: its peer was in range a moment ago, and
/// cancelling it would interrupt that connection.
enum BLEPendingConnectEvictionPolicy {
    struct PeripheralLink: Equatable {
        let uuid: String
        let isConnecting: Bool
        let isConnected: Bool
        let isBackgroundPendingConnect: Bool
        /// Nil for connects restored from a prior process.
        let pendingArmedAt: Date?
    }

    /// The oldest evictable link, or nil when there is none. Restored links
    /// (no arming time) count as oldest, and equal times break by UUID.
    static func oldestEvictableUUID(
        links: [PeripheralLink],
        excluding excludedUUID: String? = nil
    ) -> String? {
        links
            .filter {
                $0.isConnecting && !$0.isConnected
                    && $0.isBackgroundPendingConnect
                    && $0.uuid != excludedUUID
            }
            .min { lhs, rhs in
                let lhsDate = lhs.pendingArmedAt ?? .distantPast
                let rhsDate = rhs.pendingArmedAt ?? .distantPast
                return lhsDate == rhsDate ? lhs.uuid < rhs.uuid : lhsDate < rhsDate
            }?
            .uuid
    }
}
