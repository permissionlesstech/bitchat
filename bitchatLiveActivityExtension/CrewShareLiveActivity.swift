//
// CrewShareLiveActivity.swift
// bitchatLiveActivityExtension
//
// Shows on the Lock Screen and in the Dynamic Island that the user's live
// location goes out to a crew, for how much longer, and a button to stop.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import AppIntents
import SwiftUI
import WidgetKit

@main
struct BitchatLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        CrewShareLiveActivity()
    }
}

struct CrewShareLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CrewShareActivityAttributes.self) { context in
            HStack(spacing: 12) {
                CrewShareGlyph(hasProblem: context.state.hasProblem)
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .background(CrewShareGlyph.tint(context.state).opacity(0.18), in: Circle())
                CrewShareText(state: context.state)
                Spacer(minLength: 8)
                CrewShareTimeLeft(attributes: context.attributes, state: context.state)
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 84, alignment: .trailing)
                CrewShareStopButton(label: context.attributes.stopLabel)
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CrewShareGlyph(hasProblem: context.state.hasProblem)
                        .font(.title2.weight(.semibold))
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CrewShareTimeLeft(attributes: context.attributes, state: context.state)
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 96, alignment: .trailing)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        CrewShareText(state: context.state)
                        Spacer(minLength: 8)
                        CrewShareStopButton(label: context.attributes.stopLabel)
                    }
                }
            } compactLeading: {
                CrewShareGlyph(hasProblem: context.state.hasProblem)
            } compactTrailing: {
                if let endsAt = context.state.endsAt, endsAt > context.state.startsAt {
                    Text(timerInterval: context.state.startsAt...endsAt, countsDown: true, showsHours: true)
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 56)
                }
            } minimal: {
                CrewShareGlyph(hasProblem: context.state.hasProblem)
            }
            .keylineTint(CrewShareGlyph.tint(context.state))
        }
    }
}

private struct CrewShareGlyph: View {
    let hasProblem: Bool

    static func tint(_ state: CrewShareActivityAttributes.ContentState) -> Color {
        state.hasProblem ? .orange : .green
    }

    var body: some View {
        Image(systemName: hasProblem ? "location.slash.fill" : "location.fill")
            .foregroundStyle(hasProblem ? Color.orange : Color.green)
            .accessibilityHidden(true)
    }
}

private struct CrewShareText: View {
    let state: CrewShareActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: state.status)
                .font(.headline)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            if let crews = state.crews {
                Text(verbatim: crews)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .privacySensitive()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct CrewShareTimeLeft: View {
    let attributes: CrewShareActivityAttributes
    let state: CrewShareActivityAttributes.ContentState

    var body: some View {
        if let endsAt = state.endsAt, endsAt > state.startsAt {
            Text(timerInterval: state.startsAt...endsAt, countsDown: true, showsHours: true)
        } else if state.endsAt == nil {
            Text(verbatim: attributes.untilStopped)
        }
    }
}

private struct CrewShareStopButton: View {
    let label: String

    var body: some View {
        Button(intent: StopCrewShareIntent()) {
            Text(verbatim: label)
                .font(.subheadline.weight(.semibold))
        }
        .tint(.red)
        .buttonStyle(.bordered)
    }
}
