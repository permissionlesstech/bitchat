//
// CrewRadarDial.swift
// bitchat
//
// The radar itself: three rings with round distances, a compass around them,
// everyone's name where they are, and a beam that goes round.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewRadarDial: View {
    let scene: CrewRadarScene
    let orientation: CrewRadarOrientation
    /// Our own marker and everyone else's.
    let ownColor: Color
    let color: (CrewRadarScene.Member) -> Color

    var body: some View {
        CrewRadarDialCanvas(
            markers: markers,
            center: scene.center,
            reach: scene.reach,
            ownColor: ownColor,
            glide: CrewRadarGlide(points: Dictionary(
                markers.map { ($0.id, $0.point) },
                uniquingKeysWith: { first, _ in first }
            )),
            up: orientation.up
        )
        // Moves with new positions. Turning follows the phone without a delay.
        .animation(.easeInOut(duration: 0.4), value: scene)
        .environment(\.layoutDirection, .leftToRight)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    /// Everyone on the dial, whoever asks for help last, so that they are on top.
    private var markers: [CrewRadarMarker] {
        scene.members.reversed().compactMap { member in
            let point: CGPoint
            if member.isCenter {
                point = .zero
            } else if let position = member.position, let bearing = position.bearing(heading: orientation.heading) {
                let radius = position.meters / scene.reach
                let radians = bearing * .pi / 180
                point = CGPoint(x: sin(radians) * radius, y: cos(radians) * radius)
            } else {
                return nil
            }
            let isPrecise = member.position?.isPrecise == true
            let name = String(member.nickname.prefix(12))
            return CrewRadarMarker(
                id: member.fingerprint,
                name: member.position.flatMap {
                    isPrecise ? "\(name) \(CrewRadarText.distance($0.meters, isPrecise: true))" : nil
                } ?? name,
                initial: member.nickname.first.map { String($0).uppercased() } ?? "?",
                color: color(member),
                isUrgent: member.urgentStatus != nil,
                isPrecise: isPrecise,
                isCenter: member.isCenter,
                point: point
            )
        }
    }
}

private struct CrewRadarMarker {
    let id: String
    let name: String
    let initial: String
    let color: Color
    let isUrgent: Bool
    let isPrecise: Bool
    let isCenter: Bool
    /// East and north of the center, as a share of the outer ring.
    let point: CGPoint
}

/// Where the markers are while they move. A member who was not there before has
/// no way to go and shows up in place.
struct CrewRadarGlide: VectorArithmetic, Sendable {
    var points: [String: CGPoint]

    static let zero = CrewRadarGlide(points: [:])

    static func + (lhs: Self, rhs: Self) -> Self {
        CrewRadarGlide(points: lhs.points.merging(rhs.points) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) })
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        var points: [String: CGPoint] = [:]
        for (id, from) in rhs.points {
            guard let to = lhs.points[id] else { continue }
            points[id] = CGPoint(x: to.x - from.x, y: to.y - from.y)
        }
        return CrewRadarGlide(points: points)
    }

    mutating func scale(by factor: Double) {
        points = points.mapValues { CGPoint(x: $0.x * factor, y: $0.y * factor) }
    }

    var magnitudeSquared: Double {
        points.values.reduce(0) { $0 + $1.x * $1.x + $1.y * $1.y }
    }
}

private struct CrewRadarDialCanvas: View, Animatable {
    let markers: [CrewRadarMarker]
    let center: CrewRadarCenter?
    let reach: Double
    let ownColor: Color
    var glide: CrewRadarGlide
    /// The bearing that is up.
    var up: Double

    nonisolated var animatableData: AnimatablePair<CrewRadarGlide, Double> {
        get { AnimatablePair(glide, up) }
        set { (glide, up) = (newValue.first, newValue.second) }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette
    @CrewAlertColor private var alertColor
    @State private var placement = LabelPlacement()
    @State private var sweepStart = Date()

    /// Which side every label was on, so that names stay put while the radar turns.
    private final class LabelPlacement {
        var slots: [String: CrewRadarLayout.Slot] = [:]
        var ringAngle: Double?
    }

    private enum Metrics {
        static let margin: CGFloat = 24
        static let markerRadius: CGFloat = 13
        static let labelGap: CGFloat = 4
        /// Someone right beside us still stands clear of our own marker.
        static let nearestToSelf: CGFloat = 26
    }

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            Canvas { context, size in
                drawDial(in: &context, Dial(size: size))
            }
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
                Canvas { context, size in
                    // Reduce Motion: the beam rests and nothing pings.
                    let elapsed = reduceMotion ? 0 : timeline.date.timeIntervalSince(sweepStart)
                    drawBeam(in: &context, Dial(size: size), elapsed: elapsed)
                }
            }
            Canvas { context, size in
                drawMarkers(in: &context, Dial(size: size))
            }
        }
    }

    private struct Dial {
        let center: CGPoint
        let radius: CGFloat
        let bounds: CGRect

        init(size: CGSize) {
            bounds = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
            center = CGPoint(x: size.width / 2, y: size.height / 2)
            radius = max(1, min(size.width, size.height) / 2 - Metrics.margin)
        }

        func circle(_ radius: CGFloat, at point: CGPoint? = nil) -> Path {
            let point = point ?? center
            return Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        }
    }

    // MARK: - Dial

    private func font(_ size: CGFloat, _ weight: Font.Weight) -> Font {
        .bitchatSystem(size: size, weight: weight, design: theme.bodyFontDesign)
    }

    private func drawDial(in context: inout GraphicsContext, _ dial: Dial) {
        context.fill(dial.circle(dial.radius), with: .color(palette.accent.opacity(isDark ? 0.08 : 0.05)))
        for ring in 1...CrewRadarScale.ringCount {
            let isOuter = ring == CrewRadarScale.ringCount
            context.stroke(
                dial.circle(dial.radius * CGFloat(ring) / CGFloat(CrewRadarScale.ringCount)),
                with: .color(palette.accent.opacity(isOuter ? 0.35 : 0.2)),
                lineWidth: 1
            )
        }
        for degrees in stride(from: 0.0, to: 360, by: 15) {
            let isMajor = degrees.truncatingRemainder(dividingBy: 90) == 0
            var tick = Path()
            tick.move(to: CrewRadarLayout.point(from: dial.center, distance: dial.radius, angle: degrees - up))
            tick.addLine(to: CrewRadarLayout.point(
                from: dial.center, distance: dial.radius - (isMajor ? 9 : 4), angle: degrees - up
            ))
            context.stroke(tick, with: .color(palette.accent.opacity(isMajor ? 0.7 : 0.3)), lineWidth: 1)
        }
        for (index, letter) in CrewRadarText.compassLetters.enumerated() {
            let isNorth = index == 0
            context.draw(
                Text(verbatim: letter)
                    .font(font(11, isNorth ? .bold : .semibold))
                    .foregroundColor(isNorth ? palette.accent : palette.secondary),
                at: letterCenter(index, in: dial)
            )
        }
    }

    private func letterCenter(_ index: Int, in dial: Dial) -> CGPoint {
        CrewRadarLayout.point(from: dial.center, distance: dial.radius + 13, angle: Double(index) * 90 - up)
    }

    // MARK: - Markers

    private func point(of marker: CrewRadarMarker, in dial: Dial) -> CGPoint {
        let share = glide.points[marker.id] ?? marker.point
        let distance = hypot(share.x, share.y)
        guard !marker.isCenter, distance > 0 else { return dial.center }
        let onScreen = distance * dial.radius
        return CrewRadarLayout.point(
            from: dial.center,
            distance: center?.isOwn == true ? max(onScreen, Metrics.nearestToSelf) : onScreen,
            angle: atan2(share.x, share.y) * 180 / .pi - up
        )
    }

    private func drawMarkers(in context: inout GraphicsContext, _ dial: Dial) {
        let points = markers.map { point(of: $0, in: dial) }

        // Members first in line get the best place for their name.
        let resolved = zip(markers, points).reversed().map { marker, point in
            let text = context.resolve(
                Text(verbatim: marker.name)
                    .font(font(12, marker.isUrgent ? .bold : .semibold))
                    .foregroundColor(marker.isUrgent ? alertColor : palette.primary)
            )
            let size = text.measure(in: dial.bounds.size)
            return (marker: marker, point: point, text: text, size: CGSize(width: size.width + 6, height: size.height + 2))
        }
        var obstacles = zip(markers, points).map { marker, point in
            CrewRadarLayout.Obstacle(center: point, radius: reach(of: marker))
        }
        if center != nil { obstacles.append(.init(center: dial.center, radius: 12)) }
        obstacles += (0..<4).map { .init(center: letterCenter($0, in: dial), radius: 8) }

        let labels = CrewRadarLayout.placeLabels(
            resolved.map { .init(anchor: $0.point, markerRadius: reach(of: $0.marker), size: $0.size) },
            obstacles: obstacles,
            bounds: dial.bounds,
            gap: Metrics.labelGap,
            previous: resolved.map { placement.slots[$0.marker.id] }
        )
        for (item, label) in zip(resolved, labels) {
            placement.slots[item.marker.id] = label.slot
        }

        drawRingDistances(in: &context, dial, obstacles: obstacles, labels: labels.map(\.rect))
        drawCenter(in: &context, dial)
        for (marker, point) in zip(markers, points) {
            draw(marker, at: point, in: &context, dial)
        }
        for (item, label) in zip(resolved, labels) {
            context.fill(
                Path(roundedRect: label.rect, cornerRadius: 4),
                with: .color(palette.background.opacity(0.8))
            )
            context.draw(item.text, at: CGPoint(x: label.rect.midX, y: label.rect.midY))
        }
    }

    private func reach(of marker: CrewRadarMarker) -> CGFloat {
        if marker.isUrgent { return Metrics.markerRadius * 1.55 }
        return Metrics.markerRadius + (marker.isPrecise ? 6 : 2)
    }

    private func drawRingDistances(
        in context: inout GraphicsContext,
        _ dial: Dial,
        obstacles: [CrewRadarLayout.Obstacle],
        labels: [CGRect]
    ) {
        guard center != nil else { return }
        let texts = CrewRadarScale.ringMeters(reach: reach).map { meters in
            context.resolve(
                Text(verbatim: CrewRadarText.ringDistance(meters))
                    .font(font(10, .medium))
                    .foregroundColor(palette.secondary)
            )
        }
        let sizes = texts.map { $0.measure(in: dial.bounds.size) }
        let rects = { (angle: Double) in
            sizes.enumerated().map { index, size in
                CrewRadarLayout.ringLabelRect(
                    center: dial.center,
                    distance: dial.radius * CGFloat(index + 1) / CGFloat(CrewRadarScale.ringCount),
                    angle: angle,
                    size: size,
                    gap: 3
                )
            }
        }
        let angle = CrewRadarLayout.ringLabelAngle(
            rects: rects, obstacles: obstacles, labels: labels, bounds: dial.bounds, previous: placement.ringAngle
        )
        placement.ringAngle = angle
        for (text, rect) in zip(texts, rects(angle)) {
            context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
        }
    }

    private func drawCenter(in context: inout GraphicsContext, _ dial: Dial) {
        switch center {
        case .own(_, _, let isShared):
            if isShared {
                context.fill(dial.circle(14), with: .color(ownColor.opacity(0.22)))
                context.fill(dial.circle(8), with: .color(palette.background))
                context.fill(dial.circle(6), with: .color(ownColor))
            } else {
                drawHollowSelf(in: &context, dial)
            }
        case .phone:
            drawHollowSelf(in: &context, dial)
        case .middle:
            var cross = Path()
            for angle in [0.0, 90, 180, 270] {
                cross.move(to: dial.center)
                cross.addLine(to: CrewRadarLayout.point(from: dial.center, distance: 7, angle: angle))
            }
            context.stroke(cross, with: .color(palette.secondary), lineWidth: 1.5)
        case .member, nil:
            break
        }
    }

    /// Only this phone knows where we are.
    private func drawHollowSelf(in context: inout GraphicsContext, _ dial: Dial) {
        context.fill(dial.circle(6), with: .color(palette.background))
        context.stroke(dial.circle(6), with: .color(ownColor), lineWidth: 2.5)
    }

    private func draw(_ marker: CrewRadarMarker, at point: CGPoint, in context: inout GraphicsContext, _ dial: Dial) {
        let radius = Metrics.markerRadius
        let color = marker.isUrgent ? alertColor : marker.color
        if marker.isUrgent {
            context.fill(dial.circle(radius * 2.1, at: point), with: .color(color.opacity(0.18)))
            context.fill(dial.circle(radius * 1.55, at: point), with: .color(color.opacity(0.35)))
        }
        if marker.isPrecise {
            var line = Path()
            let angle = atan2(point.x - dial.center.x, dial.center.y - point.y) * 180 / .pi
            // From the edge of our own marker.
            line.move(to: CrewRadarLayout.point(from: dial.center, distance: 11, angle: angle))
            line.addLine(to: point)
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 5]))
            context.stroke(dial.circle(radius + 5, at: point), with: .color(color), lineWidth: 1.5)
        }
        context.fill(dial.circle(radius + 2, at: point), with: .color(palette.background))
        context.fill(dial.circle(radius, at: point), with: .color(color))
        context.draw(
            Text(verbatim: marker.initial)
                .font(font(12, .bold))
                .foregroundColor(isDark ? .black : .white),
            at: point
        )
    }

    // MARK: - Beam

    private func drawBeam(in context: inout GraphicsContext, _ dial: Dial, elapsed: TimeInterval) {
        let beam = CrewRadarSweep.beam(at: elapsed)
        // The gradient starts on the right, so the beam is turned to end there.
        let tail = Gradient(stops: [
            .init(color: palette.accent.opacity(0), location: 0),
            .init(color: palette.accent.opacity(0), location: 250.0 / 360),
            .init(color: palette.accent.opacity(0.08), location: 310.0 / 360),
            .init(color: palette.accent.opacity(isDark ? 0.34 : 0.26), location: 1)
        ])
        context.fill(
            dial.circle(dial.radius),
            with: .conicGradient(tail, center: dial.center, angle: .degrees(beam - 90))
        )
        var line = Path()
        line.move(to: dial.center)
        line.addLine(to: CrewRadarLayout.point(from: dial.center, distance: dial.radius, angle: beam))
        context.stroke(line, with: .color(palette.accent.opacity(0.7)), lineWidth: 1.5)

        guard !reduceMotion else { return }
        for marker in markers where !marker.isCenter {
            let point = point(of: marker, in: dial)
            let angle = atan2(point.x - dial.center.x, dial.center.y - point.y) * 180 / .pi
            guard let since = CrewRadarSweep.secondsSincePassing(angle, at: elapsed) else { continue }
            for ring in CrewRadarSweep.rings(since: since) {
                context.stroke(
                    dial.circle(Metrics.markerRadius * (1 + 0.9 * ring.spread), at: point),
                    with: .color((marker.isUrgent ? alertColor : marker.color).opacity(ring.alpha)),
                    lineWidth: 1.75
                )
            }
        }
    }
}
