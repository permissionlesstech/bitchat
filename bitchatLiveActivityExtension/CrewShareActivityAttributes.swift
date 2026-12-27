//
// CrewShareActivityAttributes.swift
// bitchatLiveActivityExtension
//
// Compiled into the app, which starts the Live Activity, and into the extension,
// which draws it.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import ActivityKit
import AppIntents
import Foundation

/// The Live Activity while the user shares their live location with a crew. It
/// never holds a position. The app fills in every text in its own language, so
/// the extension needs no translations.
struct CrewShareActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// "Sharing live", or what keeps the location from going out.
        var status: String
        var hasProblem: Bool
        /// The crews, or `nil` while previews are hidden.
        var crews: String?
        /// When the time started and when it ends. Without an end it runs until
        /// the user stops it.
        var startsAt: Date
        var endsAt: Date?
    }

    /// Shown in place of the time left when there is no end.
    var untilStopped: String
    var stopLabel: String
}

/// Stops sharing from the Lock Screen or the Dynamic Island. The system runs it
/// in the app's process, also while the app is in the background.
struct StopCrewShareIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop sharing live location"
    static let isDiscoverable = false

    @MainActor static var stop: (() -> Void)?

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.stop?()
        // Without a running app nothing is shared any more: only the activity is left.
        for activity in Activity<CrewShareActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}
