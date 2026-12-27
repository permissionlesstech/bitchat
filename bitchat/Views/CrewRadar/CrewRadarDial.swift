//
// CrewRadarDial.swift
// bitchat
//
// The radar itself: three rings with round distances, north, everyone with their
// name where they are, and us in the middle with a beam where the phone points.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CrewRadarDial: View {
    let scene: CrewRadarScene
    let orientation: CrewRadarOrientation
    let color: (CrewRadarScene.Member) -> Color

    var body: some View {
        CrewRadarDialCanvas(
            markers: markers,
            center: scene.center,
            reach: scene.reach,
            glide: CrewRadarGlide(points: Dictionary(
                markers.map { ($0.id, $0.point) },
                uniquingKeysWith: { first, _ in first }
            )),
            up: orientation.up,
            heading: orientation.heading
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
    var glide: CrewRadarGlide
    /// The bearing that is up.
    var up: Double
    /// Where the phone points, or `nil` without a compass.
    let heading: Double?

    nonisolated var animatableData: AnimatablePair<CrewRadarGlide, Double> {
        get { AnimatablePair(glide, up) }
        set { (glide, up) = (newValue.first, newValue.second) }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette
    @CrewAlertColor private var alertColor
    @State private var placement = LabelPlacement()

    /// Which side every label was on, so that names stay put while the radar turns.
    private final class LabelPlacement {
        var slots: [String: CrewRadarLayout.Slot] = [:]
        var ringAngle: Double?
    }

    private enum Metrics {
        static let margin: CGFloat = 20
        static let markerRadius: CGFloat = 16
        static let markerBorder: CGFloat = 2.5
        static let urgentHalo: CGFloat = 28
        static let labelGap: CGFloat = 1
        static let selfRadius: CGFloat = 7
        static let selfBorder: CGFloat = 3
        /// Someone right beside us still stands clear of our own marker.
        static let nearestToSelf: CGFloat = 30
        /// How far the beam shows where the phone points.
        static let beamLength: CGFloat = 46
        static let beamHalfWidth = 30.0
    }

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        Canvas { context, size in
            let dial = Dial(size: size)
            drawDial(in: &context, dial)
            drawBeam(in: &context, dial)
            drawMarkers(in: &context, dial)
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

    /// Around everything that stands on the dial.
    private var borderColor: Color { isDark ? palette.background : .white }

    private func drawDial(in context: inout GraphicsContext, _ dial: Dial) {
        // Each ring lies on the ones around it, so the dial gets darker toward us.
        for ring in (1...CrewRadarScale.ringCount).reversed() {
            let circle = dial.circle(dial.radius * CGFloat(ring) / CGFloat(CrewRadarScale.ringCount))
            context.fill(circle, with: .color(palette.primary.opacity(isDark ? 0.045 : 0.022)))
            context.stroke(circle, with: .color(palette.primary.opacity(isDark ? 0.14 : 0.10)), lineWidth: 1)
        }
        context.draw(
            Text(verbatim: CrewRadarText.north).font(font(12, .bold)).foregroundColor(alertColor),
            at: northCenter(in: dial)
        )
    }

    private func northCenter(in dial: Dial) -> CGPoint {
        CrewRadarLayout.point(from: dial.center, distance: dial.radius + 10, angle: -up)
    }

    /// Where the phone points, as on a map.
    private func drawBeam(in context: inout GraphicsContext, _ dial: Dial) {
        guard let heading, center?.isOwn == true else { return }
        // Path angles start on the right, compass angles at the top.
        let middle = heading - up - 90
        var beam = Path()
        beam.move(to: dial.center)
        beam.addArc(
            center: dial.center,
            radius: Metrics.beamLength,
            startAngle: .degrees(middle - Metrics.beamHalfWidth),
            endAngle: .degrees(middle + Metrics.beamHalfWidth),
            clockwise: false
        )
        beam.closeSubpath()
        context.fill(beam, with: .radialGradient(
            Gradient(colors: [.blue.opacity(0.45), .blue.opacity(0)]),
            center: dial.center,
            startRadius: Metrics.selfRadius,
            endRadius: Metrics.beamLength
        ))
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
                    .font(font(11, marker.isUrgent ? .bold : .semibold))
                    .foregroundColor(marker.isUrgent ? alertColor : palette.primary)
            )
            let size = text.measure(in: dial.bounds.size)
            return (marker: marker, point: point, text: text, size: CGSize(width: size.width + 6, height: size.height + 2))
        }
        var obstacles = zip(markers, points).map { marker, point in
            CrewRadarLayout.Obstacle(center: point, radius: reach(of: marker))
        }
        if center != nil { obstacles.append(.init(center: dial.center, radius: 12)) }
        obstacles.append(.init(center: northCenter(in: dial), radius: 8))
        // The compass button lies over this corner.
        obstacles.append(.init(center: CGPoint(x: dial.bounds.maxX - 20, y: dial.bounds.maxY - 28), radius: 24))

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
                Path(roundedRect: label.rect, cornerRadius: label.rect.height / 2),
                with: .color(palette.background.opacity(0.6))
            )
            context.draw(item.text, at: CGPoint(x: label.rect.midX, y: label.rect.midY))
        }
    }

    private func reach(of marker: CrewRadarMarker) -> CGFloat {
        Metrics.markerRadius + (marker.isPrecise ? 6 : Metrics.markerBorder)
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
                    size: CGSize(width: size.width + 8, height: size.height + 2)
                )
            }
        }
        let angle = CrewRadarLayout.ringLabelAngle(
            rects: rects, obstacles: obstacles, labels: labels, bounds: dial.bounds, previous: placement.ringAngle
        )
        placement.ringAngle = angle
        for (text, rect) in zip(texts, rects(angle)) {
            context.fill(
                Path(roundedRect: rect, cornerRadius: rect.height / 2),
                with: .color(palette.background.opacity(0.85))
            )
            context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
        }
    }

    private func drawCenter(in context: inout GraphicsContext, _ dial: Dial) {
        switch center {
        case .own(_, _, let isShared):
            drawSelf(in: &context, dial, isShared: isShared)
        case .phone:
            drawSelf(in: &context, dial, isShared: false)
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

    /// Hollow while only this phone knows where we are.
    private func drawSelf(in context: inout GraphicsContext, _ dial: Dial, isShared: Bool) {
        drawRaised(dial.circle(Metrics.selfRadius + Metrics.selfBorder), in: context, color: .white)
        if isShared {
            context.fill(dial.circle(Metrics.selfRadius), with: .color(.blue))
        } else {
            context.stroke(dial.circle(Metrics.selfRadius - 1.5), with: .color(.blue), lineWidth: 3)
        }
    }

    private func draw(_ marker: CrewRadarMarker, at point: CGPoint, in context: inout GraphicsContext, _ dial: Dial) {
        let radius = Metrics.markerRadius
        let color = marker.isUrgent ? alertColor : marker.color
        if marker.isUrgent {
            context.fill(dial.circle(Metrics.urgentHalo, at: point), with: .color(color.opacity(isDark ? 0.28 : 0.18)))
        }
        if marker.isPrecise {
            var line = Path()
            let angle = atan2(point.x - dial.center.x, dial.center.y - point.y) * 180 / .pi
            // From the edge of our own marker.
            line.move(to: CrewRadarLayout.point(from: dial.center, distance: 13, angle: angle))
            line.addLine(to: point)
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 5]))
            context.stroke(dial.circle(radius + 5, at: point), with: .color(color), lineWidth: 1.5)
        }
        drawRaised(dial.circle(radius + Metrics.markerBorder, at: point), in: context, color: borderColor)
        context.fill(dial.circle(radius, at: point), with: .color(color))
        context.draw(
            Text(verbatim: marker.initial)
                .font(font(14, .bold))
                .foregroundColor(isDark ? .black : .white),
            at: point
        )
    }

    /// With a soft shadow, to lift it off the dial.
    private func drawRaised(_ path: Path, in context: GraphicsContext, color: Color) {
        var raised = context
        raised.addFilter(.shadow(color: .black.opacity(0.2), radius: 3, y: 1))
        raised.fill(path, with: .color(color))
    }
}
