import SwiftUI

struct WaveformView: View {
    let samples: [Float]
    let playbackProgress: Double
    let sendProgress: Double?
    let onSeek: ((Double) -> Void)?
    let isInteractive: Bool
    @ThemedPalette private var palette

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

                if isInteractive, let onSeek = onSeek {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    guard geometry.size.width > 0 else { return }
                                    let fraction = max(0, min(1, value.location.x / geometry.size.width))
                                    onSeek(fraction)
                                }
                        )
                }
            }
        }
        .frame(height: 48)
    }
}
