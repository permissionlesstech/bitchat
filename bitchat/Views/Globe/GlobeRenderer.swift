import SwiftUI

// MARK: - Renderer

/// Draws one globe frame. Built fresh per frame from a snapshot of `GlobeCameraState` and `GlobeState`.
struct GlobeRenderer {
    let centerLat: Double
    let centerLon: Double
    let radius: Double
    let zoom: Double
    let selectedGeohash: String
    let detail: GlobeMotionDetail
    let colors: GlobeColors
    let world: GlobeWorldData
    let activityBeacons: [GlobeActivityBeacon]
    /// One device pixel in points; hairline widths are specified in pixels.
    let pixel: Double
    let fontDesign: Font.Design

    private var frame: GlobeMotionDetail.Frame { detail.frame }

    private typealias DiscPoint = GlobeGeometry.DiscPoint

    private static let fullGraticuleCurves = buildGraticuleCurves(
        step: GlobeMotionDetail.full.frame.graticuleStepDegrees
    )
    private static let balancedGraticuleCurves = buildGraticuleCurves(
        step: GlobeMotionDetail.balanced.frame.graticuleStepDegrees
    )
    private static let fastGraticuleCurves = buildGraticuleCurves(
        step: GlobeMotionDetail.fast.frame.graticuleStepDegrees
    )

    /// Precomputed trigonometric terms for graticule parallels and meridians at each
    /// motion detail level, avoiding ~1,600 sin/cos calls per frame.
    private static func graticuleCurves(for detail: GlobeMotionDetail) -> [[GlobeMath.Terms]] {
        switch detail {
        case .full:
            return fullGraticuleCurves
        case .balanced:
            return balancedGraticuleCurves
        case .fast:
            return fastGraticuleCurves
        }
    }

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
        if frame.showBorders {
            var borders = Path()
            var borderPts: [DiscPoint] = []
            for line in world.borders {
                guard projector.mayBeVisible(line) else { continue }
                borderPts.removeAll(keepingCapacity: true)
                borderPts.reserveCapacity(line.terms.count)
                var anyFront = false
                for terms in line.terms {
                    let p = projector.project(terms)
                    if p.cosC >= 0 { anyFront = true }
                    borderPts.append(DiscPoint(x: p.x, y: p.y, front: p.cosC > 0.005))
                }
                guard anyFront else { continue }
                appendRuns(GlobeGeometry.frontRuns(borderPts, closed: false), to: &borders, cx: cx, cy: cy, r: r, clip: clip)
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
            drawGeohashGrid(cells, in: &context, projector: projector, cx: cx, cy: cy, r: r, clip: clip)
            drawGeohashLabels(cells, in: &context, projector: projector, cx: cx, cy: cy, r: r)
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
        var activeCores = Path()
        var inactiveCores = Path()
        var bookmarkRings = Path()
        let activeHaloGradient = Gradient(stops: [
            .init(color: Color.orange.opacity(0.55), location: 0),
            .init(color: Color.orange.opacity(0.0), location: 1)
        ])
        let inactiveHaloGradient = Gradient(stops: [
            .init(color: colors.accent.opacity(0.35), location: 0),
            .init(color: colors.accent.opacity(0.0), location: 1)
        ])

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

            let haloRect = CGRect(
                x: sx - haloRadius,
                y: sy - haloRadius,
                width: haloRadius * 2,
                height: haloRadius * 2
            )
            context.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    isActive ? activeHaloGradient : inactiveHaloGradient,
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
            if isActive {
                activeCores.addEllipse(in: coreRect)
            } else {
                inactiveCores.addEllipse(in: coreRect)
            }
            if beacon.isBookmarked {
                let ringRadius = coreRadius + 2.5
                bookmarkRings.addEllipse(in: CGRect(
                    x: sx - ringRadius,
                    y: sy - ringRadius,
                    width: ringRadius * 2,
                    height: ringRadius * 2
                ))
            }
        }

        if !inactiveCores.isEmpty {
            context.fill(inactiveCores, with: .color(colors.accent))
        }
        if !activeCores.isEmpty {
            context.fill(activeCores, with: .color(Color.orange))
        }
        if !bookmarkRings.isEmpty {
            context.stroke(
                bookmarkRings,
                with: .color(colors.accent.opacity(0.85)),
                lineWidth: 1.2 * pixel
            )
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
        let curves = Self.graticuleCurves(for: detail)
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
        guard projector.mayBeVisible(ring) else { return }
        let pointStride = ring.count >= 64 ? frame.landPointStride : 1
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
        let canShowLabels = frame.showCityLabels && zoom >= 2.5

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

    private func drawGeohashGrid(
        _ cells: [String],
        in context: inout GraphicsContext,
        projector: GlobeMath.PreparedProjector,
        cx: Double, cy: Double, r: Double,
        clip: GlobeGeometry.ClipRect
    ) {
        let degToRad = Double.pi / 180.0
        for cell in cells {
            let isSelected = cell == selectedGeohash
            let b = Geohash.decodeBounds(cell)
            let spanLat = b.latMax - b.latMin
            let spanLon = b.lonMax - b.lonMin
            let steps = min(max(Int((spanLat / 1.5).rounded(.up)), 4), 48)
            let invSteps = 1.0 / Double(steps)

            // Hoist constant edge sin/cos terms across each edge loop and reuse
            // the frame's PreparedProjector instead of calling GlobeMath.projectRaw.
            let latMaxRad = b.latMax * degToRad
            let sinLatMax = sin(latMaxRad), cosLatMax = cos(latMaxRad)
            let latMinRad = b.latMin * degToRad
            let sinLatMin = sin(latMinRad), cosLatMin = cos(latMinRad)
            let lonMinRad = b.lonMin * degToRad
            let sinLonMin = sin(lonMinRad), cosLonMin = cos(lonMinRad)
            let lonMaxRad = b.lonMax * degToRad
            let sinLonMax = sin(lonMaxRad), cosLonMax = cos(lonMaxRad)

            var pts: [DiscPoint] = []
            pts.reserveCapacity(steps * 4)
            var anyFront = false

            // N edge (latMax, lonMin -> lonMax)
            for s in 0...steps {
                let lonRad = (b.lonMin + spanLon * Double(s) * invSteps) * degToRad
                let p = projector.project(sinLat: sinLatMax, cosLat: cosLatMax, sinLon: sin(lonRad), cosLon: cos(lonRad))
                let front = p.cosC >= 0.005
                if front { anyFront = true }
                pts.append(DiscPoint(x: p.x, y: p.y, front: front))
            }
            // E edge (latMax -> latMin, lonMax)
            for s in 1...steps {
                let latRad = (b.latMax - spanLat * Double(s) * invSteps) * degToRad
                let p = projector.project(sinLat: sin(latRad), cosLat: cos(latRad), sinLon: sinLonMax, cosLon: cosLonMax)
                let front = p.cosC >= 0.005
                if front { anyFront = true }
                pts.append(DiscPoint(x: p.x, y: p.y, front: front))
            }
            // S edge (latMin, lonMax -> lonMin)
            for s in 1...steps {
                let lonRad = (b.lonMax - spanLon * Double(s) * invSteps) * degToRad
                let p = projector.project(sinLat: sinLatMin, cosLat: cosLatMin, sinLon: sin(lonRad), cosLon: cos(lonRad))
                let front = p.cosC >= 0.005
                if front { anyFront = true }
                pts.append(DiscPoint(x: p.x, y: p.y, front: front))
            }
            // W edge (latMin -> latMax, lonMin)
            for s in 1..<steps {
                let latRad = (b.latMin + spanLat * Double(s) * invSteps) * degToRad
                let p = projector.project(sinLat: sin(latRad), cosLat: cos(latRad), sinLon: sinLonMin, cosLon: cosLonMin)
                let front = p.cosC >= 0.005
                if front { anyFront = true }
                pts.append(DiscPoint(x: p.x, y: p.y, front: front))
            }

            guard anyFront else { continue }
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

    private func drawGeohashLabels(
        _ cells: [String],
        in context: inout GraphicsContext,
        projector: GlobeMath.PreparedProjector,
        cx: Double, cy: Double, r: Double
    ) {
        let degToRad = Double.pi / 180.0
        for cell in cells {
            let isSelected = cell == selectedGeohash
            let c = Geohash.decodeCenter(cell)
            let latRad = c.lat * degToRad
            let lonRad = c.lon * degToRad
            let p = projector.project(sinLat: sin(latRad), cosLat: cos(latRad), sinLon: sin(lonRad), cosLon: cos(lonRad))
            guard p.cosC >= 0.08 else { continue }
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
            // swiftlint:disable:next no_fixed_font_size_in_views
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
