//
// GlobeView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Color palette for the globe, derived from the app theme by the caller.
struct GlobeColors: Equatable {
    let accent: Color
    let land: Color
    let coastline: Color
    let border: Color
    let oceanCenter: Color
    let oceanEdge: Color
    let atmosphere: Color
    let graticule: Color
    let grid: Color
    let label: Color
    let labelHalo: Color
    let star: Color
}

/// Live spatial activity marker projected onto the 3D globe (active chat/feed
/// places and bookmarked Saved Places).
struct GlobeActivityBeacon: Equatable, Sendable, Identifiable {
    let geohash: String
    let lat: Double
    let lon: Double
    /// Precomputed sin/cos projection terms so 60fps Canvas draws skip trig per beacon.
    let terms: GlobeMath.Terms
    /// Recent chat messages + feed notes observed in this cell.
    let activityCount: Int
    let isBookmarked: Bool

    var id: String { geohash }

    init(geohash: String, activityCount: Int, isBookmarked: Bool = false) {
        let norm = geohash.lowercased()
        let center = Geohash.decodeCenter(norm)
        self.geohash = norm
        self.lat = center.lat
        self.lon = center.lon
        self.terms = GlobeMath.Terms(lat: center.lat, lon: center.lon)
        self.activityCount = max(0, activityCount)
        self.isBookmarked = isBookmarked
    }

    static func == (lhs: GlobeActivityBeacon, rhs: GlobeActivityBeacon) -> Bool {
        lhs.geohash == rhs.geohash
            && lhs.lat == rhs.lat
            && lhs.lon == rhs.lon
            && lhs.activityCount == rhs.activityCount
            && lhs.isBookmarked == rhs.isBookmarked
    }

    static func buildBeacons(
        chatCounts: [String: Int],
        noteCounts: [String: Int],
        bookmarks: [String]
    ) -> [GlobeActivityBeacon] {
        var combined: [String: Int] = [:]
        for (gh, count) in chatCounts where Geohash.isValidGeohash(gh) && count > 0 {
            combined[gh.lowercased(), default: 0] += count
        }
        for (gh, count) in noteCounts where Geohash.isValidGeohash(gh) && count > 0 {
            combined[gh.lowercased(), default: 0] += count
        }
        let bookmarkSet = Set(bookmarks.map { $0.lowercased() }.filter(Geohash.isValidGeohash))
        for gh in bookmarkSet where combined[gh] == nil {
            combined[gh] = 0
        }
        return combined
            .map { gh, count in
                GlobeActivityBeacon(
                    geohash: gh,
                    activityCount: count,
                    isBookmarked: bookmarkSet.contains(gh)
                )
            }
            .sorted { ($0.activityCount, $0.geohash) > ($1.activityCount, $1.geohash) }
    }
}

/// Interactive orthographic globe: drag to spin (with inertia), pinch to zoom, tap to
/// focus, double tap to zoom in. The selected geohash is always the cell under the
/// crosshair at the screen center.
struct GlobeView: View {
    @ObservedObject var state: GlobeState
    let colors: GlobeColors
    let world: GlobeWorldData
    let activityBeacons: [GlobeActivityBeacon]

    @Environment(\.displayScale) private var displayScale
    @Environment(\.appTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(iOS)
    @State private var selectionFeedback = UISelectionFeedbackGenerator()
    #endif

    init(
        state: GlobeState,
        colors: GlobeColors,
        world: GlobeWorldData,
        activityBeacons: [GlobeActivityBeacon] = []
    ) {
        self.state = state
        self.colors = colors
        self.world = world
        self.activityBeacons = activityBeacons
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // Static background lives in its own layer and is not redrawn by globe movement.
                GlobeStarfield(color: colors.star)
                    .equatable()

                GlobeCanvasView(
                    camera: state.camera,
                    baseRadius: state.baseRadius,
                    selectedGeohash: state.selectedGeohash,
                    colors: colors,
                    world: world,
                    activityBeacons: activityBeacons,
                    displayScale: displayScale,
                    fontDesign: theme.bodyFontDesign
                )

                GlobeTouchLayer(state: state)
                    .equatable()

                // Isolated so its GPU opacity pulse never redraws the globe geometry.
                GlobeCrosshairOverlay(camera: state.camera, color: colors.accent)
                    .allowsHitTesting(false)
            }
            .onAppear { updateViewport(proxy.size) }
            .onChange(of: proxy.size) { _, newSize in updateViewport(newSize) }
        }
        .onChange(of: state.selectedGeohash) { previous, _ in
            guard !previous.isEmpty else { return }
            #if os(iOS)
            selectionFeedback.selectionChanged()
            #endif
        }
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: state.selectedGeohash.isEmpty ? "" : "#\(state.selectedGeohash)"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: state.animatePrecision(state.precision + 1)
            case .decrement: state.animatePrecision(state.precision - 1)
            @unknown default: break
            }
        }
    }

    private func updateViewport(_ size: CGSize) {
        let minDim = Double(min(size.width, size.height))
        state.setViewport(baseRadius: minDim * 0.44, screenMin: minDim, animateIntro: !reduceMotion)
    }
}

private struct GlobeCanvasView: View {
    @ObservedObject var camera: GlobeCameraState
    let baseRadius: Double
    let selectedGeohash: String
    let colors: GlobeColors
    let world: GlobeWorldData
    let activityBeacons: [GlobeActivityBeacon]
    let displayScale: CGFloat
    let fontDesign: Font.Design

    var body: some View {
        let renderer = GlobeRenderer(
            centerLat: camera.centerLat,
            centerLon: camera.centerLon,
            radius: baseRadius * camera.zoom,
            zoom: camera.zoom,
            selectedGeohash: selectedGeohash,
            detail: camera.resolvedDetail,
            colors: colors,
            world: world,
            activityBeacons: activityBeacons,
            pixel: 1 / max(displayScale, 1),
            fontDesign: fontDesign
        )
        Canvas(rendersAsynchronously: false) { context, size in
            renderer.draw(in: &context, size: size)
        }
    }
}

private struct GlobeCrosshairOverlay: View {
    @ObservedObject var camera: GlobeCameraState
    let color: Color

    var body: some View {
        GlobeCrosshair(color: color, isInMotion: camera.isInMotion)
            .equatable()
    }
}

// MARK: - Background and crosshair

private struct GlobeStarfield: View, Equatable {
    let color: Color

    private struct Star {
        let x: Double
        let y: Double
        let radius: Double
        let alpha: Double
    }

    private static let stars: [Star] = {
        var rng = SeededGenerator(seed: 42)
        return (0..<160).map { _ in
            Star(
                x: rng.nextUnit(),
                y: rng.nextUnit(),
                radius: 0.6 + rng.nextUnit() * 1.5,
                alpha: 0.15 + rng.nextUnit() * 0.55
            )
        }
    }()

    var body: some View {
        Canvas { context, size in
            for star in Self.stars {
                let center = CGPoint(x: star.x * size.width, y: star.y * size.height)
                let rect = CGRect(x: center.x - star.radius, y: center.y - star.radius, width: star.radius * 2, height: star.radius * 2)
                context.fill(Path(ellipseIn: rect), with: .color(color.opacity(star.alpha)))
            }
        }
        .allowsHitTesting(false)
    }

    /// Deterministic SplitMix64 so the sky is the same every time the picker opens.
    private struct SeededGenerator {
        var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func nextUnit() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(1 << 53)
        }
    }
}

private struct GlobeCrosshair: View, Equatable {
    let color: Color
    let isInMotion: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    nonisolated static func == (lhs: GlobeCrosshair, rhs: GlobeCrosshair) -> Bool {
        lhs.color == rhs.color && lhs.isInMotion == rhs.isInMotion
    }

    private var isPaused: Bool {
        isInMotion || reduceMotion || scenePhase != .active || isLowPowerMode
    }

    var body: some View {
        // Static vector geometry + Core Animation opacity pulse runs entirely on the
        // compositor with zero CPU/SwiftUI redraw ticks while idle.
        Canvas { context, size in
            let shading = GraphicsContext.Shading.color(color)
            let cx = size.width / 2
            let cy = size.height / 2
            let gap: CGFloat = 5
            let len: CGFloat = 9
            var path = Path()
            path.move(to: CGPoint(x: cx - gap - len, y: cy))
            path.addLine(to: CGPoint(x: cx - gap, y: cy))
            path.move(to: CGPoint(x: cx + gap, y: cy))
            path.addLine(to: CGPoint(x: cx + gap + len, y: cy))
            path.move(to: CGPoint(x: cx, y: cy - gap - len))
            path.addLine(to: CGPoint(x: cx, y: cy - gap))
            path.move(to: CGPoint(x: cx, y: cy + gap))
            path.addLine(to: CGPoint(x: cx, y: cy + gap + len))
            context.stroke(path, with: shading, lineWidth: 1.6)
            context.fill(Path(ellipseIn: CGRect(x: cx - 1.8, y: cy - 1.8, width: 3.6, height: 3.6)), with: shading)
        }
        .modifier(
            PulsingOpacityModifier(
                active: !isPaused,
                minOpacity: 0.45,
                pausedOpacity: 0.9,
                pulseAnimation: .timingCurve(0.4, 0.0, 0.2, 1.0, duration: 1.1).repeatForever(autoreverses: true),
                pauseAnimation: .linear(duration: 0.12)
            )
        )
        .onReceive(
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
                .receive(on: RunLoop.main)
        ) { _ in
            isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}
