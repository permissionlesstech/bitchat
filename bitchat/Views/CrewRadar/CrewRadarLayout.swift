//
// CrewRadarLayout.swift
// bitchat
//
// Places the radar's labels so that they cover neither markers nor one another.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreGraphics
import Foundation

enum CrewRadarLayout {
    /// Something round that labels keep clear of.
    struct Obstacle {
        let center: CGPoint
        let radius: CGFloat
    }

    /// A member's name beside its marker, which takes `markerRadius` around `anchor`.
    struct Label {
        let anchor: CGPoint
        let markerRadius: CGFloat
        let size: CGSize
    }

    /// Where a name goes around its marker, in order of preference.
    enum Slot: CaseIterable {
        case below, above, right, left
    }

    /// Screen angles for the ring distances, clockwise from up; they avoid the
    /// compass letters of a radar with north up.
    static let ringLabelAngles: [Double] = [135, 45, 225, 315]

    /// Puts each label, in order, on the side of its marker where it covers the
    /// least of `obstacles`, of labels placed before it and of what lies outside
    /// `bounds`. The slot in `previous` wins a tie, so that names stay put while
    /// the radar turns.
    static func placeLabels(
        _ labels: [Label],
        obstacles: [Obstacle],
        bounds: CGRect,
        gap: CGFloat,
        previous: [Slot?] = []
    ) -> [(slot: Slot, rect: CGRect)] {
        var placed: [CGRect] = []
        return labels.enumerated().map { index, label in
            let kept = previous.indices.contains(index) ? previous[index] : nil
            let best = firstCheapest(([kept].compactMap { $0 } + Slot.allCases).map { slot in
                (slot: slot, rect: rect(for: label, in: slot, gap: gap, bounds: bounds))
            }) { cost($0.rect, obstacles: obstacles, labels: placed, bounds: bounds) }
            placed.append(best.rect)
            return best
        }
    }

    /// The one of `ringLabelAngles` at which the ring distances cover the least.
    static func ringLabelAngle(
        rects: (Double) -> [CGRect],
        obstacles: [Obstacle],
        labels: [CGRect],
        bounds: CGRect,
        previous: Double?
    ) -> Double {
        firstCheapest([previous].compactMap { $0 } + ringLabelAngles) { angle in
            rects(angle).reduce(0) { $0 + cost($1, obstacles: obstacles, labels: labels, bounds: bounds) }
        }
    }

    /// A ring distance beside the ring line, where the ring crosses `angle`.
    static func ringLabelRect(
        center: CGPoint, distance: CGFloat, angle: Double, size: CGSize, gap: CGFloat
    ) -> CGRect {
        let point = self.point(from: center, distance: distance, angle: angle)
        let isOnRight = point.x >= center.x
        return CGRect(
            x: isOnRight ? point.x + gap : point.x - gap - size.width,
            y: point.y - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// The point at `angle` degrees clockwise from up.
    static func point(from center: CGPoint, distance: CGFloat, angle: Double) -> CGPoint {
        let radians = angle * .pi / 180
        return CGPoint(
            x: center.x + CGFloat(sin(radians)) * distance,
            y: center.y - CGFloat(cos(radians)) * distance
        )
    }

    /// The first of the cheapest: `min(by:)` leaves open which one of a tie wins.
    private static func firstCheapest<T>(_ candidates: [T], cost: (T) -> CGFloat) -> T {
        var best = candidates[0]
        var bestCost = cost(best)
        for candidate in candidates.dropFirst() where bestCost > 0 {
            let candidateCost = cost(candidate)
            if candidateCost < bestCost {
                (best, bestCost) = (candidate, candidateCost)
            }
        }
        return best
    }

    private static func rect(for label: Label, in slot: Slot, gap: CGFloat, bounds: CGRect) -> CGRect {
        let reach = label.markerRadius + gap
        let (anchor, size) = (label.anchor, label.size)
        let origin: CGPoint
        switch slot {
        case .below: origin = CGPoint(x: anchor.x - size.width / 2, y: anchor.y + reach)
        case .above: origin = CGPoint(x: anchor.x - size.width / 2, y: anchor.y - reach - size.height)
        case .right: origin = CGPoint(x: anchor.x + reach, y: anchor.y - size.height / 2)
        case .left: origin = CGPoint(x: anchor.x - reach - size.width, y: anchor.y - size.height / 2)
        }
        // Slid back inside where it can be, never off the canvas.
        return CGRect(
            x: min(max(origin.x, bounds.minX), max(bounds.minX, bounds.maxX - size.width)),
            y: min(max(origin.y, bounds.minY), max(bounds.minY, bounds.maxY - size.height)),
            width: size.width,
            height: size.height
        )
    }

    /// How much of something `rect` covers: an area, so that the least covering side wins.
    private static func cost(
        _ rect: CGRect, obstacles: [Obstacle], labels: [CGRect], bounds: CGRect
    ) -> CGFloat {
        var cost = area(rect) - overlap(rect, bounds)
        for label in labels { cost += overlap(rect, label) }
        for obstacle in obstacles where touches(rect, obstacle) {
            let box = CGRect(
                x: obstacle.center.x - obstacle.radius,
                y: obstacle.center.y - obstacle.radius,
                width: obstacle.radius * 2,
                height: obstacle.radius * 2
            )
            // At least a little, so that a corner just touching a marker counts.
            cost += max(overlap(rect, box), 1)
        }
        return cost
    }

    private static func touches(_ rect: CGRect, _ obstacle: Obstacle) -> Bool {
        let dx = obstacle.center.x - min(max(obstacle.center.x, rect.minX), rect.maxX)
        let dy = obstacle.center.y - min(max(obstacle.center.y, rect.minY), rect.maxY)
        return dx * dx + dy * dy < obstacle.radius * obstacle.radius
    }

    private static func overlap(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let shared = lhs.intersection(rhs)
        return shared.isNull ? 0 : area(shared)
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }
}
