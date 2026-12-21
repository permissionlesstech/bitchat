//
// TestConstants.swift
// PushGatewayTests
//

import Foundation

/// Time limits for the gateway tests. They follow the rules in
/// `bitchatTests/README.md`, which `TestTimingHygieneTests` also checks here.
enum TestConstants {
    /// Deadline for a wait that is expected to succeed. A wait returns as soon as
    /// its condition holds, so only a real failure pays for this.
    static let settleTimeout: TimeInterval = 30.0

    /// For the timer that must NOT be the one that ends a test step. A test proves
    /// which timer fired by making the other one impossible to reach, not by
    /// measuring elapsed time.
    static let unlosableInterval: TimeInterval = 3600
}
