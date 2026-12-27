import SwiftUI

struct WaveformView: View {
    let samples: [Float]
    let playbackProgress: Double
    let sendProgress: Double?
    let onSeek: ((Double) -> Void)?
    let isInteractive: Bool
    @ThemedPalette private var palette

    static let accessibilityStep: Double = 0.1

    static func adjustedProgress(
        current: Double,
        direction: AccessibilityAdjustmentDirection,
        step: Double = accessibilityStep
    ) -> Double {
        let clamped = max(0, min(1, current))
        switch direction {
        case .increment:
            return min(1, clamped + step)
        case .decrement:
            return max(0, clamped - step)
        @unknown default:
            return clamped
        }
    }

    static func accessibilityPercentageText(for progress: Double) -> String {
        let percent = Int((max(0, min(1, progress)) * 100).rounded())
        return "\(percent)%"
    }

    private var clampedPlayback: Double {
        max(0, min(1, playbackProgress))
    }

    private var clampedSend: Double? {
        guard let sendProgress = sendProgress else { return nil }
        return max(0, min(1, sendProgress))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Canvas { context, size in
                    let count = samples.count
                    guard count > 0 else { return }
                    let width = max(size.width, 1)
                    let height = max(size.height, 1)
                    let barWidth = max(width / CGFloat(count), 1)
                    let rectWidth = max(barWidth * 0.7, 1)
                    let invCount = 1.0 / Double(count)
                    let playbackCutoff = clampedPlayback
                    let sendCutoff = clampedSend

                    // Batch all ~120 bars into at most 3 CoreGraphics fill calls
                    // instead of 120 individual Path allocations + draws per 20 Hz frame.
                    var playedPath = Path()
                    var sentPath = Path()
                    var unplayedPath = Path()

                    for index in 0..<count {
                        let normalized = max(0, min(samples[index], 1))
                        let barHeight = CGFloat(normalized) * height
                        let rect = CGRect(
                            x: CGFloat(index) * barWidth,
                            y: (height - barHeight) * 0.5,
                            width: rectWidth,
                            height: barHeight
                        )
                        let binPosition = Double(index) * invCount
                        if binPosition <= playbackCutoff {
                            playedPath.addRect(rect)
                        } else if let sendCutoff, binPosition <= sendCutoff {
                            sentPath.addRect(rect)
                        } else {
                            unplayedPath.addRect(rect)
                        }
                    }

                    if !unplayedPath.isEmpty {
                        context.fill(unplayedPath, with: .color(palette.secondary.opacity(0.35)))
                    }
                    if !sentPath.isEmpty {
                        context.fill(sentPath, with: .color(palette.accentBlue))
                    }
                    if !playedPath.isEmpty {
                        context.fill(playedPath, with: .color(palette.accent))
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .accessibilityHidden(true)

                if isInteractive, let onSeek = onSeek {
                    // VoiceOver exposes this waveform scrubber via .accessibilityAdjustableAction
                    // (slider semantics), not a discrete button tap.
                    // swiftlint:disable:next accessibility_trait_for_button
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { location in
                            guard geometry.size.width > 0 else { return }
                            let fraction = max(0, min(1, location.x / geometry.size.width))
                            onSeek(fraction)
                        }
                        .accessibilityElement()
                        .accessibilityLabel(Text(verbatim: "Voice note playback position"))
                        .accessibilityValue(Text(verbatim: Self.accessibilityPercentageText(for: clampedPlayback)))
                        .accessibilityAdjustableAction { direction in
                            let target = Self.adjustedProgress(current: clampedPlayback, direction: direction)
                            onSeek(target)
                        }
                }
            }
        }
        .frame(height: 48)
    }
}
