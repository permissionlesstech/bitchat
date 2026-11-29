import SwiftUI

// MARK: - Renderer

/// Draws one globe frame. Built fresh per frame from a snapshot of `GlobeState`.
struct GlobeRenderer {
    let centerLat: Double
    let centerLon: Double
    let radius: Double
    let zoom: Double
    let selectedGeohash: String
    let detail: GlobeMotionDetail.Frame
    let colors: GlobeColors
    let world: GlobeWorldData
    let activityBeacons: [GlobeActivityBeacon]
    /// One device pixel in points; hairline widths are specified in pixels.
    let pixel: Double
    let fontDesign: Font.Design

    private typealias DiscPoint = GlobeGeometry.DiscPoint

    /// Precomputed trigonometric terms for graticule parallels and meridians at each
    /// motion detail step (4°, 8°, 10°), avoiding ~1,600 sin/cos calls per frame.
    private static let graticuleCurvesByStep: [Int: [[GlobeMath.Terms]]] = [
        4: buildGraticuleCurves(step: 4),
        8: buildGraticuleCurves(step: 8),
        10: buildGraticuleCurves(step: 10)
    ]

    private static func buildGraticuleCurves(step: Double) -> [[GlobeMath.Terms]] {
        var curves: [[GlobeMath.Terms]] = []
        for lat in stride(from: -75.0, through: 75.0, by: 15) {
            curves.append(stride(from: -180.0, through: 180.0, by: step).map { GlobeMath.Terms(lat: lat, lon: $0) })
        }
        for lon in stride(from: -180.0, to: 180.0, by: 15) {
            curves.append(stride(from: -90.0, through: 90.0, by: step).map { GlobeMath.Terms(lat: $0, lon: lon) })
        }
        return curves
    }

    func draw(in context: inout GraphicsContext, size: CGSize) {
        guard radius > 0, size.width > 0, size.height > 0 else { return }
        let cx = Double(size.width) / 2
        let cy = Double(size.height) / 2
        let r = radius
        let center = CGPoint(x: cx, y: cy)
        let projector = GlobeMath.PreparedProjector(centerLat: centerLat, centerLon: centerLon)
        let inversionSamples = GlobeGeometry.unprojectInversionSamples(centerLat: centerLat, centerLon: centerLon)
        let clip = GlobeGeometry.ClipRect(size: size)
        let screenRect = CGRect(origin: .zero, size: size)
        // Once the disc covers the screen, the sphere-wide gradients are constant across
        // it (and their huge coordinates would only cost precision), so draw flat fills.
        let coverRadius = (cx * cx + cy * cy).squareRoot() + 2
        let discCoversScreen = r > coverRadius
        let gradientsMatter = r < Double(min(size.width, size.height)) * 10

        func disc(_ discRadius: Double) -> Path {
            if discRadius > coverRadius { return Path(screenRect) }
            return Path(ellipseIn: CGRect(x: cx - discRadius, y: cy - discRadius, width: discRadius * 2, height: discRadius * 2))
        }

        // Atmosphere glow
        if !discCoversScreen {
            context.fill(disc(r * 1.22), with: .radialGradient(
                Gradient(stops: [
                    .init(color: colors.atmosphere.opacity(0.30), location: 0),
                    .init(color: colors.atmosphere.opacity(0.12), location: 0.75),
                    .init(color: colors.atmosphere.opacity(0), location: 1)
                ]),
                center: center,
                startRadius: 0,
                endRadius: r * 1.22
            ))
        }

        // Ocean sphere
        if gradientsMatter {
            context.fill(disc(r), with: .radialGradient(
                Gradient(stops: [
                    .init(color: colors.oceanCenter, location: 0),
                    .init(color: colors.oceanCenter, location: 0.7),
                    .init(color: colors.oceanEdge, location: 1)
                ]),
                center: CGPoint(x: cx - r * 0.32, y: cy - r * 0.38),
                startRadius: 0,
                endRadius: r * 1.5
            ))
        } else {
            context.fill(Path(screenRect), with: .color(colors.oceanCenter))
        }

        drawGraticule(in: &context, projector: projector, cx: cx, cy: cy, r: r, clip: clip)

        // Fill every landmass first. Non-inverted rings are batched into one CG path
        // fill; coastlines are drawn in a separate final pass so a large continent fill
        // can never cover an island outline drawn earlier.
        var landFill = Path()
        var coastlines = Path()
        for ring in world.land {
            drawLand(
                ring,
                in: &context,
                projector: projector,
                inversionSamples: inversionSamples,
                cx: cx, cy: cy, r: r,
                clip: clip,
                landFill: &landFill,
                coastlines: &coastlines
            )
        }
        if !landFill.isEmpty {
            context.fill(landFill, with: .color(colors.land))
        }
        context.stroke(coastlines, with: .color(colors.coastline), lineWidth: 1.4 * pixel)

        // Country borders are restored when interaction settles.
        if detail.showBorders {
            var borders = Path()
            for line in world.borders {
                let pts = line.terms.map { terms -> (DiscPoint, Bool) in
                    let p = projector.project(terms)
                    return (DiscPoint(x: p.x, y: p.y, front: p.cosC > 0.005), p.cosC >= 0)
                }
                guard pts.contains(where: { $0.1 }) else { continue }
                appendRuns(GlobeGeometry.frontRuns(pts.map(\.0), closed: false), to: &borders, cx: cx, cy: cy, r: r, clip: clip)
            }
            context.stroke(borders, with: .color(colors.border), lineWidth: 1.2 * pixel)
        }

        // Sphere shading: dark limb + night side for 3D depth
        if gradientsMatter {
            context.fill(disc(r + 1), with: .radialGradient(
                Gradient(stops: [
                    .init(color: .black.opacity(0), location: 0),
                    .init(color: .black.opacity(0), location: 0.62),
                    .init(color: .black.opacity(0.34), location: 0.88),
                    .init(color: .black.opacity(0.72), location: 1)
                ]),
                center: CGPoint(x: cx - r * 0.25, y: cy - r * 0.3),
                startRadius: 0,
                endRadius: r * 1.35
            ))
            context.fill(disc(r + 1), with: .linearGradient(
                Gradient(stops: [
                    .init(color: .black.opacity(0), location: 0),
                    .init(color: .black.opacity(0), location: 0.55),
                    .init(color: .black.opacity(0.42), location: 1)
                ]),
                startPoint: CGPoint(x: cx - r * 0.7, y: cy - r * 0.7),
                endPoint: CGPoint(x: cx + r * 0.75, y: cy + r * 0.8)
            ))
        }

        // Dots follow the zoom at every detail level; only their labels wait for rest.
        drawCities(in: &context, projector: projector, cx: cx, cy: cy, r: r, size: size)
        drawActivityBeacons(in: &context, projector: projector, cx: cx, cy: cy, r: r, size: size)

        // The grid is drawn at every detail level, including while dragging.
        if !selectedGeohash.isEmpty {
            let cells = visibleCells
            drawGeohashGrid(cells, in: &context, cx: cx, cy: cy, r: r, clip: clip)
            drawGeohashLabels(cells, in: &context, cx: cx, cy: cy, r: r)
        }
    }

    private func drawActivityBeacons(
        in context: inout GraphicsContext,
        projector: GlobeMath.PreparedProjector,
        cx: Double,
        cy: Double,
        r: Double,
        size: CGSize
    ) {
        guard !activityBeacons.isEmpty else { return }
        for beacon in activityBeacons {
            let projected = projector.project(beacon.terms)
            guard projected.cosC > 0.05 else { continue }
            let sx = cx + projected.x * r
            let sy = cy + projected.y * r
            guard sx >= -24, sx <= Double(size.width) + 24,
                  sy >= -24, sy <= Double(size.height) + 24 else {
                continue
            }

            let isActive = beacon.activityCount > 0
            let haloRadius: Double = isActive
                ? min(18.0, 8.0 + log2(Double(beacon.activityCount) + 1.0) * 3.0)
                : 7.0
            let coreRadius: Double = isActive ? 3.5 : 2.5
            let beaconColor: Color = isActive ? Color.orange : colors.accent

            let haloRect = CGRect(
                x: sx - haloRadius,
                y: sy - haloRadius,
                width: haloRadius * 2,
                height: haloRadius * 2
            )
            context.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: beaconColor.opacity(isActive ? 0.55 : 0.35), location: 0),
                        .init(color: beaconColor.opacity(0.0), location: 1)
                    ]),
                    center: CGPoint(x: sx, y: sy),
                    startRadius: 0,
                    endRadius: haloRadius
                )
            )

            let coreRect = CGRect(
                x: sx - coreRadius,
                y: sy - coreRadius,
                width: coreRadius * 2,
                height: coreRadius * 2
            )
            context.fill(Path(ellipseIn: coreRect), with: .color(beaconColor))
            if beacon.isBookmarked {
                let ringRadius = coreRadius + 2.5
                let ringRect = CGRect(
                    x: sx - ringRadius,
                    y: sy - ringRadius,
                    width: ringRadius * 2,
                    height: ringRadius * 2
                )
                context.stroke(
                    Path(ellipseIn: ringRect),
                    with: .color(colors.accent.opacity(0.85)),
                    lineWidth: 1.2 * pixel
                )
            }
        }
    }

    private var visibleCells: [String] {
        var cells = [selectedGeohash]
        for neighbor in Geohash.neighbors(of: selectedGeohash) where !cells.contains(neighbor) {
            cells.append(neighbor)
        }
        return cells
    }

    private func screen(_ p: CGPoint, cx: Double, cy: Double, r: Double) -> CGPoint {
        CGPoint(x: cx + Double(p.x) * r, y: cy + Double(p.y) * r)
    }

    private func appendRuns(_ runs: [[CGPoint]], to path: inout Path, cx: Double, cy: Double, r: Double, clip: GlobeGeometry.ClipRect) {
        for run in runs where run.count >= 2 {
            for k in 1..<run.count {
                guard let segment = GlobeGeometry.clipSegment(
                    screen(run[k - 1], cx: cx, cy: cy, r: r),
                    screen(run[k], cx: cx, cy: cy, r: r),
                    to: clip
                ) else { continue }
                path.move(to: segment.0)
                path.addLine(to: segment.1)
            }
        }
    }

    private func drawGraticule(
        in context: inout GraphicsContext,
        projector: GlobeMath.PreparedProjector,
        cx: Double, cy: Double, r: Double,
        clip: GlobeGeometry.ClipRect
    ) {
        let stepKey = Int(detail.graticuleStepDegrees.rounded())
        let curves = Self.graticuleCurvesByStep[stepKey] ?? Self.buildGraticuleCurves(step: detail.graticuleStepDegrees)
        var path = Path()
        for curve in curves {
            var prev: GlobeMath.Projection?
            for terms in curve {
                let p = projector.project(terms)
                if p.cosC > 0.02 {
                    if let pp = prev, let segment = GlobeGeometry.clipSegment(
                        CGPoint(x: cx + pp.x * r, y: cy + pp.y * r),
                        CGPoint(x: cx + p.x * r, y: cy + p.y * r),
                        to: clip
                    ) {
                        path.move(to: segment.0)
                        path.addLine(to: segment.1)
                    }
                    prev = p
                } else {
                    prev = nil
                }
            }
        }
        context.stroke(path, with: .color(colors.graticule), lineWidth: pixel)
    }

    private func drawLand(
        _ ring: GlobeRing,
        in context: inout GraphicsContext,
        projector: GlobeMath.PreparedProjector,
        inversionSamples: [GlobeGeometry.UnprojectedSample],
        cx: Double, cy: Double, r: Double,
        clip: GlobeGeometry.ClipRect,
        landFill: inout Path,
        coastlines: inout Path
    ) {
        let pointStride = ring.count >= 64 ? detail.landPointStride : 1
        let n = (ring.count - 1) / pointStride + 1
        guard n >= 3 else { return }

        var anyFront = false
        var anyBack = false
        var pts: [DiscPoint] = []
        pts.reserveCapacity(n)
        for i in 0..<n {
            let p = projector.project(ring.terms[min(i * pointStride, ring.count - 1)])
            if p.cosC >= 0 { anyFront = true } else { anyBack = true }
            pts.append(DiscPoint(x: p.x, y: p.y, front: p.cosC > 0.005))
        }
        guard anyFront else { return }

        appendRuns(GlobeGeometry.frontRuns(pts), to: &coastlines, cx: cx, cy: cy, r: r, clip: clip)
        guard pts.contains(where: \.front) else { return }
        let polygon = GlobeGeometry.fillPolygon(pts, cx: cx, cy: cy, r: r)
        guard polygon.count >= 3 else { return }
        let invert = anyBack && GlobeGeometry.projectedFillNeedsInversion(
            polygon: polygon,
            ring: ring,
            cx: cx,
            cy: cy,
            r: r,
            centerLat: centerLat,
            centerLon: centerLon,
            samples: inversionSamples
        )
        let clipped = GlobeGeometry.clipPolygon(polygon, to: clip)
        guard clipped.count >= 3 else { return }

        if invert {
            // Even-odd filling with the globe disc flips the one ring whose horizon
            // closure the projection put on the wrong side.
            var path = Path()
            let clipBounds = CGRect(x: clip.left, y: clip.top, width: clip.right - clip.left, height: clip.bottom - clip.top)
            let discRect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
            if discRect.contains(clipBounds) {
                path.addRect(clipBounds)
            } else {
                path.addEllipse(in: discRect)
            }
            path.addLines(clipped)
            path.closeSubpath()
            context.fill(path, with: .color(colors.land), style: FillStyle(eoFill: true))
        } else {
            landFill.addLines(clipped)
            landFill.closeSubpath()
        }
    }

    private func fill(
        _ pts: [DiscPoint],
        color: Color,
        in context: inout GraphicsContext,
        cx: Double, cy: Double, r: Double,
        clip: GlobeGeometry.ClipRect
    ) {
        guard pts.contains(where: \.front) else { return }
        let poly = GlobeGeometry.fillPolygon(pts, cx: cx, cy: cy, r: r)
        guard poly.count >= 3 else { return }
        let clipped = GlobeGeometry.clipPolygon(poly, to: clip)
        guard clipped.count >= 3 else { return }
        var path = Path()
        path.addLines(clipped)
        path.closeSubpath()
        context.fill(path, with: .color(color))
    }

    private func drawCities(
        in context: inout GraphicsContext,
        projector: GlobeMath.PreparedProjector,
        cx: Double, cy: Double, r: Double,
        size: CGSize
    ) {
        let maxRank: Int
        if zoom < 2 {
            maxRank = 1
        } else if zoom < 8 {
            maxRank = 3
        } else if zoom < 40 {
            maxRank = 4
        } else {
            maxRank = 10
        }
        let width = Double(size.width)
        let height = Double(size.height)

        // Batch city dots into 4 quantized opacity bands per color so dozens of visible
        // cities become at most 8 fill calls instead of one CG fill per dot.
        let alphaBands: [Double] = [0.35, 0.58, 0.80, 1.0]
        var capitalPaths = Array(repeating: Path(), count: alphaBands.count)
        var cityPaths = Array(repeating: Path(), count: alphaBands.count)
        var labels: [(name: String, point: CGPoint, alpha: Double)] = []
        let canShowLabels = detail.showCityLabels && zoom >= 2.5

        // `world.cities` is sorted by `rank` ascending, so we can stop as soon as we
        // pass `maxRank`.
        for city in world.cities {
            if city.rank > maxRank { break }
            let p = projector.project(city.terms)
            guard p.cosC >= 0.03 else { continue }
            let sx = cx + p.x * r
            let sy = cy + p.y * r
            guard sx >= -50, sx <= width + 50, sy >= -50, sy <= height + 50 else { continue }

            let alpha = min(max(p.cosC, 0.25), 1)
            let important = city.capital || city.megacity
            let dotRadius = important ? 2.6 : 1.8
            let dotRect = CGRect(x: sx - dotRadius, y: sy - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
            let band = min(alphaBands.count - 1, Int(((alpha - 0.25) / 0.75) * Double(alphaBands.count)))
            if city.capital {
                capitalPaths[band].addEllipse(in: dotRect)
            } else {
                cityPaths[band].addEllipse(in: dotRect)
            }

            if canShowLabels && (zoom >= 6 || important) {
                labels.append((city.name, CGPoint(x: sx + dotRadius + 3, y: sy), alpha))
            }
        }

        for band in alphaBands.indices {
            if !cityPaths[band].isEmpty {
                context.fill(cityPaths[band], with: .color(colors.label.opacity(alphaBands[band] * 0.85)))
            }
            if !capitalPaths[band].isEmpty {
                context.fill(capitalPaths[band], with: .color(colors.accent.opacity(alphaBands[band])))
            }
        }

        for label in labels {
            drawLabel(
                label.name,
                at: label.point,
                anchor: .leading,
                size: 10,
                weight: .medium,
                color: colors.label.opacity(200 / 255 * label.alpha),
                halo: colors.labelHalo.opacity(140 / 255 * label.alpha),
                in: &context
            )
        }
    }

    private func drawGeohashGrid(_ cells: [String], in context: inout GraphicsContext, cx: Double, cy: Double, r: Double, clip: GlobeGeometry.ClipRect) {
        for cell in cells {
            let isSelected = cell == selectedGeohash
            let b = Geohash.decodeBounds(cell)
            let spanLat = b.latMax - b.latMin
            let spanLon = b.lonMax - b.lonMin
            let steps = min(max(Int((spanLat / 1.5).rounded(.up)), 4), 48)

            // Sample the cell boundary: N edge l->r, E edge t->b, S edge r->l, W edge b->t
            var pts: [DiscPoint] = []
            pts.reserveCapacity(steps * 4 + 4)
            func add(_ lat: Double, _ rawLon: Double) {
                // Keep the boundary continuous across the antimeridian relative to the view.
                var lon = rawLon
                while lon - centerLon > 180 { lon -= 360 }
                while lon - centerLon < -180 { lon += 360 }
                let p = GlobeMath.projectRaw(lat: lat, lon: lon, centerLat: centerLat, centerLon: centerLon)
                pts.append(DiscPoint(x: p.x, y: p.y, front: p.cosC >= 0.005))
            }
            for s in 0...steps { add(b.latMax, b.lonMin + spanLon * Double(s) / Double(steps)) }
            for s in 1...steps { add(b.latMax - spanLat * Double(s) / Double(steps), b.lonMax) }
            for s in 1...steps { add(b.latMin, b.lonMax - spanLon * Double(s) / Double(steps)) }
            for s in 1..<steps { add(b.latMin + spanLat * Double(s) / Double(steps), b.lonMin) }

            guard pts.contains(where: \.front) else { continue }
            var outline = Path()
            appendRuns(GlobeGeometry.frontRuns(pts), to: &outline, cx: cx, cy: cy, r: r, clip: clip)

            if isSelected {
                fill(pts, color: colors.accent.opacity(0.20), in: &context, cx: cx, cy: cy, r: r, clip: clip)
                context.stroke(outline, with: .color(colors.accent.opacity(0.35)), lineWidth: 7 * pixel)
                context.stroke(outline, with: .color(colors.accent), lineWidth: 3.2 * pixel)
            } else {
                fill(pts, color: colors.grid.opacity(0.05), in: &context, cx: cx, cy: cy, r: r, clip: clip)
                context.stroke(outline, with: .color(colors.grid), lineWidth: 1.6 * pixel)
            }
        }
    }

    private func drawGeohashLabels(_ cells: [String], in context: inout GraphicsContext, cx: Double, cy: Double, r: Double) {
        for cell in cells {
            let isSelected = cell == selectedGeohash
            let c = Geohash.decodeCenter(cell)
            guard let p = GlobeMath.project(lat: c.lat, lon: c.lon, centerLat: centerLat, centerLon: centerLon),
                  p.cosC >= 0.08 else { continue }
            drawLabel(
                cell,
                at: CGPoint(x: cx + p.x * r, y: cy + p.y * r),
                anchor: .center,
                size: isSelected ? 12.5 : 10,
                weight: isSelected ? .semibold : .medium,
                color: isSelected ? colors.accent : colors.label.opacity(160 / 255 * min(max(p.cosC, 0.4), 1)),
                halo: colors.labelHalo.opacity(isSelected ? 200 / 255 : 120 / 255),
                in: &context
            )
        }
    }

    /// Text with a thin halo in the background color so labels stay legible over land,
    /// grid lines and the limb shading. Uses 4 cardinal halo offsets (5 draws total vs 9).
    private func drawLabel(
        _ string: String,
        at point: CGPoint,
        anchor: UnitPoint,
        size: CGFloat,
        weight: Font.Weight,
        color: Color,
        halo: Color,
        in context: inout GraphicsContext
    ) {
        var resolved = context.resolve(
            Text(verbatim: string).font(.system(size: size, weight: weight, design: fontDesign))
        )
        resolved.shading = .color(halo)
        let w = size * 0.09
        for (dx, dy) in [(-w, 0), (w, 0), (0, -w), (0, w)] {
            context.draw(resolved, at: CGPoint(x: point.x + dx, y: point.y + dy), anchor: anchor)
        }
        resolved.shading = .color(color)
        context.draw(resolved, at: point, anchor: anchor)
    }
}

