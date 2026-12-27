//
// CrewShareActivityController.swift
// bitchat
//
// Keeps the Live Activity in step with the live location shares: one activity
// for all crews together, with the time left and a button to stop.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)
import ActivityKit
import BitLogger
import Foundation

@MainActor
final class CrewShareActivityController {
    private var activity: Activity<CrewShareActivityAttributes>?
    private(set) var shown: CrewShareActivityAttributes.ContentState?
    var hidesCrews: () -> Bool = { NotificationPrivacySettings.hideMessagePreviews }
    /// Updates run one after another, so that an end never overtakes an update.
    private var work: Task<Void, Never>?

    /// Shares do not survive a restart, so an activity left by an earlier run
    /// would claim a share that is gone.
    func start(onStop: @escaping @MainActor () -> Void) {
        guard !TestEnvironment.isRunningTests else { return }
        StopCrewShareIntent.stop = onStop
        guard activity == nil else { return }
        perform {
            for leftover in Activity<CrewShareActivityAttributes>.activities {
                await leftover.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    func show(
        _ shares: [Data: CrewShare],
        health: CrewShareHealth,
        groupName: (Data) -> String?
    ) {
        guard !shares.isEmpty else {
            end()
            return
        }
        let state = Self.contentState(
            for: shares,
            health: health,
            hidesCrews: hidesCrews(),
            groupName: groupName
        )
        guard state != shown else { return }
        guard !TestEnvironment.isRunningTests else {
            shown = state
            return
        }
        let content = ActivityContent(state: state, staleDate: state.endsAt)
        if let activity, activity.activityState == .active || activity.activityState == .stale {
            nonisolated(unsafe) let current = activity
            perform { await current.update(content) }
            shown = state
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            activity = try Activity.request(
                attributes: CrewShareActivityAttributes(
                    untilStopped: CrewRadarText.durationLabel(.untilStopped),
                    stopLabel: CrewRadarText.stop
                ),
                content: content
            )
            shown = state
        } catch {
            // iOS starts one only while the app is in front. The share runs all the same.
            SecureLogger.debug("Crew share Live Activity did not start: \(error.localizedDescription)", category: .session)
        }
    }

    private func end() {
        shown = nil
        guard let activity else { return }
        self.activity = nil
        nonisolated(unsafe) let finished = activity
        perform { await finished.end(nil, dismissalPolicy: .immediate) }
    }

    private func perform(_ step: @escaping @MainActor () async -> Void) {
        let previous = work
        work = Task { @MainActor in
            await previous?.value
            await step()
        }
    }

    /// One state for all shares: it counts down to the last end, as long as every
    /// share has one.
    static func contentState(
        for shares: [Data: CrewShare],
        health: CrewShareHealth,
        hidesCrews: Bool,
        groupName: (Data) -> String?
    ) -> CrewShareActivityAttributes.ContentState {
        let ends = shares.values.map(\.endsAt)
        let names = shares.keys.compactMap(groupName).sorted().map { "#\($0)" }
        return .init(
            status: CrewRadarText.shareStatus(health),
            hasProblem: CrewRadarText.isProblem(health),
            crews: hidesCrews || names.isEmpty ? nil : names.joined(separator: ", "),
            startsAt: shares.values.map(\.startedAt).min() ?? .distantPast,
            endsAt: ends.contains(nil) ? nil : ends.compactMap { $0 }.max()
        )
    }
}
#endif
