//
// RejectionTally.swift
// PushGatewayCore
//
// Counts rejected HTTP answers (401, 429, 503) for the operator log.
// The summary line holds only fixed words, status codes and counts.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

/// Counts rejected answers by HTTP status. It returns a summary line at most
/// once per interval, so a flood of rejected requests costs one log line and
/// not one line per request.
///
/// The gateway logs no identifiers. This type sees only status codes, so the
/// line cannot hold a pubkey, a device token or a client IP.
///
/// The type has no timer. A line comes only with a rejection. So the counts
/// from the end of a flood show in the next line, and that line can come later.
final class RejectionTally: @unchecked Sendable {
    /// 401 is a failed auth. 429 is a rate limit or a connection limit.
    /// 503 is the registration capacity limit.
    static let countedStatuses = [401, 429, 503]

    private let interval: TimeInterval
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]
    private var lastLineAt: Date?

    init(interval: TimeInterval = 60) {
        self.interval = interval
    }

    /// Counts `status`. Returns a line with the counts since the last line when
    /// the last line is at least one interval old. Returns `nil` in all other
    /// cases. The caller passes the clock, so tests need no sleep.
    func record(status: Int, now: Date) -> String? {
        guard Self.countedStatuses.contains(status) else { return nil }
        return lock.withLock {
            counts[status, default: 0] += 1
            if let last = lastLineAt, now.timeIntervalSince(last) < interval {
                return nil
            }
            // All three statuses are always in the line, so its shape is fixed.
            let fields = Self.countedStatuses.map { "\($0)=\(counts[$0, default: 0])" }
            counts.removeAll()
            lastLineAt = now
            return "rejected: " + fields.joined(separator: " ")
        }
    }
}
