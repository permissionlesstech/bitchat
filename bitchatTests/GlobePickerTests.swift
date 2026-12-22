import CoreGraphics
import Foundation
import Observation
import Synchronization
import Testing
@testable import bitchat

struct GlobeMathTests {
    @Test func preparedProjectorMatchesReferenceProjection() {
        let centers: [(Double, Double)] = [(0, 0), (45.25, 12.5), (-72, 179.5)]
        let points: [(Double, Double)] = [(0, 0), (51.5074, -0.1278), (-33.8688, 151.2093), (89, -179.9)]
        for (centerLat, centerLon) in centers {
            let projector = GlobeMath.PreparedProjector(centerLat: centerLat, centerLon: centerLon)
            for (lat, lon) in points {
                let actual = projector.project(GlobeMath.Terms(lat: lat, lon: lon))
                let expected = GlobeMath.projectRaw(lat: lat, lon: lon, centerLat: centerLat, centerLon: centerLon)
                #expect(abs(expected.x - actual.x) < 1e-9)
                #expect(abs(expected.y - actual.y) < 1e-9)
                #expect(abs(expected.cosC - actual.cosC) < 1e-9)
            }
        }
    }

    @Test func unprojectInvertsProjection() throws {
        let p = GlobeMath.projectRaw(lat: 48.2, lon: 16.4, centerLat: 40, centerLon: 10)
        let location = try #require(GlobeMath.unproject(x: p.x, y: p.y, centerLat: 40, centerLon: 10))
        #expect(abs(location.lat - 48.2) < 1e-9)
        #expect(abs(location.lon - 16.4) < 1e-9)
        #expect(GlobeMath.unproject(x: 0.9, y: 0.9, centerLat: 0, centerLon: 0) == nil)
    }

    @Test func unprojectClampsPoleBoundaryAndRejectsNonFiniteInputs() throws {
        let repro = try #require(
            GlobeMath.unproject(x: 0, y: -cos(34.5 * .pi / 180), centerLat: 34.5, centerLon: 0)
        )
        #expect(repro.lat.isFinite)
        #expect(repro.lon.isFinite)
        #expect(abs(repro.lat - 90) < 1e-6)

        for tenths in -900...900 {
            let centerLat = Double(tenths) / 10.0
            let projectedPoleOffset = cos(centerLat * .pi / 180)
            for y in [-projectedPoleOffset, projectedPoleOffset] {
                let location = try #require(
                    GlobeMath.unproject(x: 0, y: y, centerLat: centerLat, centerLon: 12.5)
                )
                #expect(location.lat.isFinite)
                #expect(location.lon.isFinite)
                #expect(location.lat >= -90 && location.lat <= 90)
                #expect(location.lon >= -180 && location.lon <= 180)
            }
        }

        for angle in stride(from: 0.0, to: 360.0, by: 15.0) {
            let rad = angle * .pi / 180
            let limb = try #require(
                GlobeMath.unproject(x: cos(rad), y: sin(rad), centerLat: 34.5, centerLon: -70)
            )
            #expect(limb.lat.isFinite)
            #expect(limb.lon.isFinite)
        }

        #expect(GlobeMath.unproject(x: .nan, y: 0, centerLat: 0, centerLon: 0) == nil)
        #expect(GlobeMath.unproject(x: 0, y: .nan, centerLat: 0, centerLon: 0) == nil)
        #expect(GlobeMath.unproject(x: .infinity, y: 0, centerLat: 0, centerLon: 0) == nil)
        #expect(GlobeMath.unproject(x: 0, y: 0, centerLat: .nan, centerLon: 0) == nil)
        #expect(GlobeMath.unproject(x: 0, y: 0, centerLat: 0, centerLon: .infinity) == nil)
    }

    @Test func zoomForPrecisionStaysWithinInteractiveBounds() {
        for precision in 1...GlobeMath.maxPrecision {
            let zoom = GlobeMath.zoomForPrecision(precision, baseRadius: 400, screenMin: 900)
            #expect(zoom >= GlobeMath.minZoom)
            #expect(zoom <= GlobeMath.maxZoom)
        }
    }

    /// The +/- buttons frame a precision; the pinch-driven precision must agree, or the
    /// first pinch after a button tap would jump to another cell size.
    @Test func autoPrecisionAgreesWithFramedPrecision() {
        let base = 400.0, screen = 900.0
        for precision in 2...GlobeMath.maxPrecision {
            let zoom = GlobeMath.zoomForPrecision(precision, baseRadius: base, screenMin: screen)
            guard zoom > GlobeMath.minZoom, zoom < GlobeMath.maxZoom else { continue }
            #expect(GlobeMath.autoPrecision(globeRadius: base * zoom, screenMin: screen) == precision)
        }
    }

    @Test func cellSpansMatchGeohashBounds() {
        for precision in 1...8 {
            let b = Geohash.decodeBounds(Geohash.encode(latitude: 10, longitude: 10, precision: precision))
            #expect(abs((b.latMax - b.latMin) - GlobeMath.cellSpanLat(precision: precision)) < 1e-9)
            #expect(abs((b.lonMax - b.lonMin) - GlobeMath.cellSpanLon(precision: precision)) < 1e-9)
        }
    }
}

struct GlobeGeometryTests {
    private let square = [
        GlobeGeometry.DiscPoint(x: -0.5, y: -0.5, front: true),
        GlobeGeometry.DiscPoint(x: 0.5, y: -0.5, front: true),
        GlobeGeometry.DiscPoint(x: 0.5, y: 0.5, front: true),
        GlobeGeometry.DiscPoint(x: -0.5, y: 0.5, front: true)
    ]

    @Test func closedFullyVisibleRingConnectsLastPointToFirst() throws {
        let runs = GlobeGeometry.frontRuns(square, closed: true)
        let run = try #require(runs.first)
        #expect(runs.count == 1)
        #expect(run.count == square.count + 1)
        #expect(run.first == run.last)
    }

    @Test func openFullyVisibleLineDoesNotConnectLastPointToFirst() throws {
        let runs = GlobeGeometry.frontRuns(square, closed: false)
        let run = try #require(runs.first)
        #expect(runs.count == 1)
        #expect(run.count == square.count)
        #expect(run.first != run.last)
    }

    @Test func ringCrossingTheLimbSplitsIntoFrontRuns() {
        let pts = [
            GlobeGeometry.DiscPoint(x: -0.5, y: 0, front: true),
            GlobeGeometry.DiscPoint(x: 0, y: 0, front: true),
            GlobeGeometry.DiscPoint(x: 0.5, y: 0, front: false),
            GlobeGeometry.DiscPoint(x: 0.2, y: 0.2, front: true)
        ]
        let runs = GlobeGeometry.frontRuns(pts, closed: false)
        #expect(runs.count == 2)
        #expect(runs.allSatisfy { $0.count >= 2 })
    }

    @Test func polygonContainsDistinguishesInsideAndOutsidePoints() {
        let polygon = [CGPoint(x: -10, y: -10), CGPoint(x: 10, y: -10), CGPoint(x: 10, y: 10), CGPoint(x: -10, y: 10)]
        #expect(GlobeGeometry.polygonContains(polygon, x: 0, y: 0))
        #expect(!GlobeGeometry.polygonContains(polygon, x: 20, y: 0))
    }

    @Test func ringContainsDistinguishesInsideAndOutsideCoordinates() {
        let ring = GlobeRing(lats: [-10, -10, 10, 10], lons: [-10, 10, 10, -10])
        #expect(GlobeGeometry.ringContains(ring, lat: 0, lon: 0))
        #expect(!GlobeGeometry.ringContains(ring, lat: 20, lon: 0))
    }

    @Test func ringContainsHandlesTheAntimeridian() {
        let ring = GlobeRing(lats: [-10, -10, 10, 10], lons: [170, -170, -170, 170])
        #expect(GlobeGeometry.ringContains(ring, lat: 0, lon: 180))
        #expect(GlobeGeometry.ringContains(ring, lat: 0, lon: -175))
        #expect(!GlobeGeometry.ringContains(ring, lat: 20, lon: 180))
        #expect(!GlobeGeometry.ringContains(ring, lat: 0, lon: 0))
    }

    @Test func clipSegmentClampsToRect() throws {
        let rect = GlobeGeometry.ClipRect(left: 0, top: 0, right: 10, bottom: 10)
        let clipped = try #require(GlobeGeometry.clipSegment(CGPoint(x: -10, y: 5), CGPoint(x: 20, y: 5), to: rect))
        #expect(clipped.0 == CGPoint(x: 0, y: 5))
        #expect(clipped.1 == CGPoint(x: 10, y: 5))
        #expect(GlobeGeometry.clipSegment(CGPoint(x: -10, y: -5), CGPoint(x: 20, y: -5), to: rect) == nil)
    }

    @Test func clipPolygonKeepsOnlyTheVisiblePart() {
        let rect = GlobeGeometry.ClipRect(left: 0, top: 0, right: 10, bottom: 10)
        let clipped = GlobeGeometry.clipPolygon(
            [CGPoint(x: -5, y: -5), CGPoint(x: 15, y: -5), CGPoint(x: 15, y: 15), CGPoint(x: -5, y: 15)],
            to: rect
        )
        #expect(clipped.count == 4)
        #expect(clipped.allSatisfy { $0.x >= 0 && $0.x <= 10 && $0.y >= 0 && $0.y <= 10 })
    }

    @Test func smallVisibleRingIsNotInverted() {
        let ring = GlobeRing(lats: [-10, -10, 10, 10], lons: [-10, 10, 10, -10])
        let projector = GlobeMath.PreparedProjector(centerLat: 0, centerLon: 0)
        let pts = ring.terms.map { terms -> GlobeGeometry.DiscPoint in
            let p = projector.project(terms)
            return GlobeGeometry.DiscPoint(x: p.x, y: p.y, front: p.cosC > 0.005)
        }
        let polygon = GlobeGeometry.fillPolygon(pts, cx: 100, cy: 100, r: 100)
        #expect(!GlobeGeometry.projectedFillNeedsInversion(
            polygon: polygon, ring: ring, cx: 100, cy: 100, r: 100, centerLat: 0, centerLon: 0
        ))
    }
}

struct GlobeMotionDetailTests {
    @Test func fullDetailPreservesAllGlobeFeatures() {
        let detail = GlobeMotionDetail.full.frame
        #expect(detail.landPointStride == 1)
        #expect(detail.showBorders)
        #expect(detail.showCityLabels)
    }

    @Test func balancedDetailPreservesOrientationAndSelection() {
        let detail = GlobeMotionDetail.balanced.frame
        #expect(detail.landPointStride == 2)
        #expect(detail.showBorders)
        #expect(!detail.showCityLabels)
    }

    @Test func fastDetailUsesMinimumMovingFrameWork() {
        let detail = GlobeMotionDetail.fast.frame
        #expect(detail.landPointStride == 2)
        #expect(!detail.showBorders)
        #expect(!detail.showCityLabels)
    }

    @Test func adaptiveDetailDegradesOnSlowFramesAndRecoversWithHysteresis() {
        #expect(GlobeMotionDetail.full.next(averageFrameMillis: 24) == .balanced)
        #expect(GlobeMotionDetail.balanced.next(averageFrameMillis: 32) == .fast)
        #expect(GlobeMotionDetail.fast.next(averageFrameMillis: 17) == .balanced)
        #expect(GlobeMotionDetail.balanced.next(averageFrameMillis: 17) == .full)
        #expect(GlobeMotionDetail.balanced.next(averageFrameMillis: 20) == .balanced)
        #expect(GlobeMotionDetail.full.next(averageFrameMillis: .nan) == .fast)
    }

    private func record(_ governor: inout GlobeMotionGovernor, frames: Int, millis: Double) -> [GlobeMotionDetail] {
        (0..<frames).map { _ in
            governor.recordFrame(millis: millis)
            return governor.detail
        }
    }

    /// Regression: dropping detail makes frames fast, and stepping back up mid-drag
    /// made the grid, neighbor cells and labels flash on and off.
    @Test func detailNeverStepsBackUpDuringOneMotion() {
        var governor = GlobeMotionGovernor()
        #expect(governor.detail == .full)
        governor.beginSession()
        #expect(governor.detail == .balanced)
        var seen = record(&governor, frames: 8, millis: 33)
        seen += record(&governor, frames: 64, millis: 8)
        seen += record(&governor, frames: 8, millis: 33)
        seen += record(&governor, frames: 64, millis: 8)
        #expect(seen.contains(.fast))
        // Monotonic: once a level is dropped it never returns within the session.
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1 <= $0 })
        governor.endSession()
        #expect(governor.detail == .full)
    }

    @Test func smoothSessionsStartTheNextOneHigherUntilOneDegrades() {
        var governor = GlobeMotionGovernor()
        governor.beginSession()
        _ = record(&governor, frames: 16, millis: 8)
        governor.endSession()
        governor.beginSession()
        #expect(governor.detail == .full)
        _ = record(&governor, frames: 8, millis: 26)
        #expect(governor.detail == .balanced)
        governor.endSession()
        // Having failed once, later smooth sessions stop retrying the upgrade, so
        // detail doesn't alternate from one gesture to the next.
        for _ in 0..<3 {
            governor.beginSession()
            #expect(governor.detail == .balanced)
            _ = record(&governor, frames: 16, millis: 8)
            governor.endSession()
        }
    }

    @Test func easingRunsFromZeroToOneMonotonically() {
        #expect(GlobeEasing.fastOutSlowIn(0) == 0)
        #expect(GlobeEasing.fastOutSlowIn(1) == 1)
        var previous = 0.0
        for step in 1...20 {
            let value = GlobeEasing.fastOutSlowIn(Double(step) / 20)
            #expect(value >= previous)
            previous = value
        }
        #expect(GlobeEasing.fastOutSlowIn(0.5) > 0.7)
    }
}

@MainActor
struct GlobeStateTests {
    @Test func selectionFollowsTheViewCenterOnceLaidOut() {
        let state = GlobeState(targetLat: 48.2, targetLon: 16.4, initialPrecision: 4, startZoomedOut: false)
        #expect(state.selectedGeohash.isEmpty)
        state.setViewport(baseRadius: 170, screenMin: 390)
        #expect(state.selectedGeohash == Geohash.encode(latitude: 48.2, longitude: 16.4, precision: 4))
    }

    @Test func introWithoutAnimationJumpsStraightToTheTarget() {
        let state = GlobeState(targetLat: 37.77, targetLon: -122.42, initialPrecision: 5, startZoomedOut: true)
        state.setViewport(baseRadius: 170, screenMin: 390, animateIntro: false)
        #expect(state.precision == 5)
        #expect(state.selectedGeohash == Geohash.encode(latitude: 37.77, longitude: -122.42, precision: 5))
        #expect(!state.camera.isAnimating)
    }

    @Test func pinchingInRaisesPrecisionAndRotationClampsNearThePoles() {
        let state = GlobeState(targetLat: 0, targetLon: 0, initialPrecision: 1, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390)
        let before = state.precision
        state.zoomBy(64)
        #expect(state.precision > before)
        state.rotateBy(dx: 0, dy: 1_000_000)
        #expect(state.camera.centerLat <= 89)
        #expect(state.selectedGeohash.count == state.precision)
    }

    @Test func zoomStaysWithinBounds() {
        let state = GlobeState(targetLat: 0, targetLon: 0, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390)
        state.zoomBy(0.0001)
        #expect(state.camera.zoom == GlobeMath.minZoom)
        state.zoomBy(1e12)
        #expect(state.camera.zoom == GlobeMath.maxZoom)
        // Pinching tops out around block-sized cells; finer precision is button-only.
        #expect(state.precision == GlobeMath.autoPrecision(globeRadius: state.globeRadius, screenMin: 390))
        #expect(state.precision >= 7)
    }

    @Test func interactionCancelsAnimationsAndRestoresFullDetail() {
        let state = GlobeState(targetLat: 0, targetLon: 0, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390)
        state.animatePrecision(4)
        #expect(state.camera.isAnimating)
        #expect(state.camera.motionDetail == .balanced)
        state.beginInteraction()
        #expect(!state.camera.isAnimating)
        #expect(state.camera.isInteracting)
        state.endInteraction()
        #expect(!state.camera.isInMotion)
        #expect(state.camera.motionDetail == .full)
        #expect(state.camera.frameDetail == GlobeMotionDetail.full.frame)
    }

    @Test func releasingIntoAFlingKeepsTheSameMotionSession() {
        let state = GlobeState(targetLat: 0, targetLon: 0, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390)
        state.beginInteraction()
        #expect(state.camera.motionDetail == .balanced)
        state.endInteraction(flingVelocityX: 800, flingVelocityY: 0)
        #expect(!state.camera.isInteracting)
        #expect(state.camera.isAnimating)
        #expect(state.camera.motionDetail == .balanced)
        state.beginInteraction()
        #expect(!state.camera.isAnimating)
        #expect(state.camera.motionDetail == .balanced)
        state.endInteraction()
        #expect(state.camera.motionDetail == .full)
    }

    /// Review regression (PR #1807): `zzzz`'s center is 89.91°, past the ±89° drag
    /// limit. The animated intro used to clamp there and select `zzzf`, while the
    /// Reduce Motion path kept `zzzz`.
    @Test func polarIntroLandsOnTheRequestedCellWithAndWithoutAnimation() {
        let target = GeohashPickerView.initialTarget(initialGeohash: "zzzz", nearbyGeohashes: [])
        #expect(target.lat > 89)

        let animated = GlobeState(targetLat: target.lat, targetLon: target.lon, initialPrecision: target.precision, startZoomedOut: true)
        animated.setViewport(baseRadius: 170, screenMin: 390, animateIntro: true)
        #expect(animated.camera.isAnimating)
        animated.tick(100)
        animated.tick(110)
        #expect(!animated.camera.isAnimating)
        #expect(animated.selectedGeohash == "zzzz")

        let still = GlobeState(targetLat: target.lat, targetLon: target.lon, initialPrecision: target.precision, startZoomedOut: true)
        still.setViewport(baseRadius: 170, screenMin: 390, animateIntro: false)
        #expect(still.selectedGeohash == "zzzz")
        #expect(still.camera.centerLat == animated.camera.centerLat)
    }

    @Test func draggingFromAPolarTargetNeverSnapsBackToTheDragLimit() {
        let center = Geohash.decodeCenter("zzzz")
        let state = GlobeState(targetLat: center.lat, targetLon: center.lon, initialPrecision: 4, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390)
        let start = state.camera.centerLat
        state.rotateBy(dx: 0, dy: 50)
        #expect(state.camera.centerLat == start)
        state.rotateBy(dx: 0, dy: -0.01)
        #expect(state.camera.centerLat < start)
        #expect(state.camera.centerLat > 89)
        state.rotateBy(dx: 0, dy: -1_000_000)
        #expect(state.camera.centerLat == -89)
    }

    @Test func slowFlingsAreIgnored() {
        let state = GlobeState(targetLat: 0, targetLon: 0, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390)
        state.fling(vx: 10, vy: -10)
        #expect(!state.camera.isAnimating)
        state.fling(vx: 800, vy: 0)
        #expect(state.camera.isAnimating)
        state.cancelAnimations()
    }

    @Test func focusNearProjectedPoleKeepsCameraFinite() throws {
        let state = GlobeState(targetLat: 34.5, targetLon: 10, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390, animateIntro: false)
        let tapped = try #require(
            GlobeMath.unproject(
                x: 0,
                y: -cos(34.5 * .pi / 180),
                centerLat: state.camera.centerLat,
                centerLon: state.camera.centerLon
            )
        )
        state.focus(lat: tapped.lat, lon: tapped.lon, zoomIn: false)
        state.tick(1.0)
        state.tick(2.0)
        #expect(state.camera.centerLat.isFinite)
        #expect(state.camera.centerLon.isFinite)
        #expect(abs(state.camera.centerLat - 90) < 1e-6)
        #expect(!state.selectedGeohash.isEmpty)
    }

    @Test func nonFiniteInputsDoNotPoisonCameraState() {
        let fallbackState = GlobeState(targetLat: .nan, targetLon: .infinity, initialPrecision: 2, startZoomedOut: true)
        fallbackState.setViewport(baseRadius: .infinity, screenMin: 390, animateIntro: false)
        #expect(fallbackState.baseRadius == 0)
        #expect(fallbackState.camera.centerLat == 0)
        #expect(fallbackState.camera.centerLon == -70)
        #expect(fallbackState.camera.zoom == GlobeMath.minZoom)

        let state = GlobeState(targetLat: 34.5, targetLon: 10, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 170, screenMin: 390, animateIntro: false)
        let initialGeohash = state.selectedGeohash

        state.animateTo(lat: .nan, lon: 10)
        state.animateTo(lat: 34.5, lon: .nan)
        state.animateTo(lat: .infinity, lon: 10)
        state.animateTo(lat: 34.5, lon: -.infinity)
        state.animateTo(lat: 34.5, lon: 10, zoom: .nan)
        state.animateTo(lat: 34.5, lon: 10, duration: .nan)
        state.animateTo(lat: 34.5, lon: 10, duration: 0)
        state.focus(lat: .nan, lon: 10, zoomIn: false)
        state.focus(lat: .nan, lon: 10, zoomIn: true)
        state.rotateBy(dx: .nan, dy: 0)
        state.rotateBy(dx: 0, dy: .nan)
        state.rotateBy(dx: .infinity, dy: 0)
        state.fling(vx: .nan, vy: 0)
        state.fling(vx: 0, vy: .nan)
        state.fling(vx: .infinity, vy: 0)
        state.tick(.nan)
        state.tick(0.5)
        state.tick(1.0)

        #expect(!state.camera.isAnimating)
        #expect(state.camera.centerLat == 34.5)
        #expect(state.camera.centerLon == 10)
        #expect(state.camera.zoom == GlobeMath.minZoom)
        #expect(state.selectedGeohash == initialGeohash)

        state.animateTo(lat: 48.2, lon: 16.4, duration: 0.2)
        state.tick(1.0)
        state.tick(1.3)
        #expect(!state.camera.isAnimating)
        #expect(abs(state.camera.centerLat - 48.2) < 1e-9)
        #expect(abs(state.camera.centerLon - 16.4) < 1e-9)
    }
}

struct GlobeWorldDataTests {
    private static let landURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("bitchat/Resources/Globe/world_land.geojson.zlib")

    private static func loadLandData() throws -> Data {
        let compressed = try Data(contentsOf: landURL)
        return try #require(GlobeWorldData.decompress(compressed))
    }

    /// Regression: Eurasia wraps the antimeridian at Chukotka, and the old relative-
    /// longitude test counted the ±180° seam as a crossing, so open ocean read as
    /// inside Eurasia and its fill was flipped over the Pacific and Atlantic.
    @Test func bundledLandClassifiesOceansAndContinents() throws {
        let land = GlobeWorldData.parseLand(try Self.loadLandData())
        #expect(land.count > 100)
        func isLand(_ lat: Double, _ lon: Double) -> Bool {
            land.contains { GlobeGeometry.ringContains($0, lat: lat, lon: lon) }
        }
        for (lat, lon) in [(0.0, -150.0), (32.3, -64.8), (40.0, -50.0), (-30.0, 80.0), (10.0, -30.0), (60.0, -85.0)] {
            #expect(!isLand(lat, lon), "ocean at \(lat),\(lon) read as land")
        }
        for (lat, lon) in [(55.75, 37.62), (64.7, 177.5), (39.9, 116.4), (39.0, -98.0), (-15.8, -47.9), (0.0, 20.0)] {
            #expect(isLand(lat, lon), "land at \(lat),\(lon) read as ocean")
        }
    }

    /// No visible ocean pixel may be painted by a land fill, from any vantage point.
    @Test func landFillsLeaveVisibleOceanUncovered() throws {
        let land = GlobeWorldData.parseLand(try Self.loadLandData())
        let size = CGSize(width: 402, height: 874)
        let cx = 201.0, cy = 437.0
        let clip = GlobeGeometry.ClipRect(size: size)
        let oceans: [(Double, Double)] = [(32.3, -64.8), (40, -50), (30, -20), (0, -150), (-30, 80)]
        for centerLat in stride(from: -60.0, through: 60, by: 30) {
            for centerLon in stride(from: -180.0, to: 180, by: 30) {
                for zoom in [1.0, 3, 8] {
                    let r = 0.44 * 402 * zoom
                    let projector = GlobeMath.PreparedProjector(centerLat: centerLat, centerLon: centerLon)
                    for ocean in oceans {
                        guard let p = GlobeMath.project(lat: ocean.0, lon: ocean.1, centerLat: centerLat, centerLon: centerLon),
                              (p.x * p.x + p.y * p.y).squareRoot() < 0.98 else { continue }
                        let point = CGPoint(x: cx + p.x * r, y: cy + p.y * r)
                        guard CGRect(origin: .zero, size: size).contains(point) else { continue }
                        for ring in land {
                            let projected = ring.terms.map { projector.project($0) }
                            guard projected.contains(where: { $0.cosC >= 0 }) else { continue }
                            let pts = projected.map { GlobeGeometry.DiscPoint(x: $0.x, y: $0.y, front: $0.cosC > 0.005) }
                            let polygon = GlobeGeometry.fillPolygon(pts, cx: cx, cy: cy, r: r)
                            let invert = projected.contains(where: { $0.cosC < 0 }) && GlobeGeometry.projectedFillNeedsInversion(
                                polygon: polygon, ring: ring, cx: cx, cy: cy, r: r, centerLat: centerLat, centerLon: centerLon
                            )
                            let clipped = GlobeGeometry.clipPolygon(polygon, to: clip)
                            guard clipped.count >= 3 else { continue }
                            let path = CGMutablePath()
                            if invert { path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r)) }
                            path.addLines(between: clipped)
                            path.closeSubpath()
                            #expect(
                                !path.contains(point, using: invert ? .evenOdd : .winding),
                                "ocean \(ocean) painted as land viewing \(centerLat),\(centerLon) at zoom \(zoom)"
                            )
                        }
                    }
                }
            }
        }
    }

    @Test func parsesPolygonsMultiPolygonsAndLines() {
        let land = Data("""
        {"type":"GeometryCollection","geometries":[
          {"type":"Polygon","coordinates":[[[0,0],[10,0],[10,10],[0,0]]]},
          {"type":"MultiPolygon","coordinates":[[[[20,20],[30,20],[30,30],[20,20]]],[[[1,1],[2,2]]]]}
        ]}
        """.utf8)
        let rings = GlobeWorldData.parseLand(land)
        #expect(rings.count == 2)
        // GeoJSON positions are [lon, lat].
        #expect(rings[0].lons == [0, 10, 10, 0])
        #expect(rings[0].lats == [0, 0, 10, 0])
        #expect(rings[0].terms.count == rings[0].count)

        let borders = Data("""
        {"type":"GeometryCollection","geometries":[
          {"type":"LineString","coordinates":[[0,0],[1,1]]},
          {"type":"MultiLineString","coordinates":[[[2,2],[3,3],[4,4]],[[5,5]]]}
        ]}
        """.utf8)
        let lines = GlobeWorldData.parseBorders(borders)
        #expect(lines.map(\.count) == [2, 3])
    }

    @Test func parsesCities() {
        let cities = GlobeWorldData.parseCities(Data("""
        {"cities":[{"n":"Vienna","r":1,"cap":1,"mega":0,"pop":1,"lon":16.37,"lat":48.2},{"n":"broken"}]}
        """.utf8))
        #expect(cities.count == 1)
        #expect(cities[0].name == "Vienna")
        #expect(cities[0].capital)
        #expect(!cities[0].megacity)
        #expect(abs(cities[0].terms.sinLat - sin(48.2 * .pi / 180)) < 1e-12)
        #expect(abs(cities[0].terms.sinLon - sin(16.37 * .pi / 180)) < 1e-12)
    }
}

@MainActor
struct GeohashPickerTargetTests {
    @Test func prefersTheGivenGeohash() {
        let target = GeohashPickerView.initialTarget(initialGeohash: "u2edk", nearbyGeohashes: ["u2"])
        let center = Geohash.decodeCenter("u2edk")
        #expect(target.lat == center.lat)
        #expect(target.lon == center.lon)
        #expect(target.precision == 5)
    }

    @Test func fallsBackToTheCoarsestNearbyChannel() {
        let target = GeohashPickerView.initialTarget(initialGeohash: "", nearbyGeohashes: ["u2edk", "u2e", "u2edk7q"])
        #expect(target.precision == 3)
        #expect(target.lat == Geohash.decodeCenter("u2e").lat)
    }

    @Test func defaultsToAWideWorldView() {
        let target = GeohashPickerView.initialTarget(initialGeohash: nil, nearbyGeohashes: [])
        #expect(target.lat == 20)
        #expect(target.lon == 0)
        #expect(target.precision == 2)
    }

    @Test func coverageMatchesTheChannelLevels() {
        #expect(GeohashCoverage.level(forLength: 1) == .region)
        #expect(GeohashCoverage.level(forLength: 4) == .province)
        #expect(GeohashCoverage.level(forLength: 5) == .city)
        #expect(GeohashCoverage.level(forLength: 12) == .building)
        #expect(GeohashCoverage.string(forPrecision: 5, locale: Locale(identifier: "de_DE")) == "~4.9 km")
        #expect(GeohashCoverage.string(forPrecision: 2, locale: Locale(identifier: "en_US")) == "~777 mi")
    }

    @Test func worldDataSortsCitiesStablyByRankAscending() {
        let cities = [
            GlobeCity(name: "Low", lat: 0, lon: 0, rank: 4, capital: false, megacity: false),
            GlobeCity(name: "TopA", lat: 1, lon: 1, rank: 1, capital: true, megacity: false),
            GlobeCity(name: "Mid", lat: 2, lon: 2, rank: 3, capital: false, megacity: true),
            GlobeCity(name: "TopB", lat: 3, lon: 3, rank: 1, capital: false, megacity: true)
        ]
        let world = GlobeWorldData(land: [], borders: [], cities: cities)
        #expect(world.cities.map(\.name) == ["TopA", "TopB", "Mid", "Low"])
    }

    @Test func clipPolygonFastAcceptsInsideAndRejectsOutside() {
        let rect = GlobeGeometry.ClipRect(left: 0, top: 0, right: 100, bottom: 100)
        let inside = [CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 10), CGPoint(x: 50, y: 90)]
        #expect(GlobeGeometry.clipPolygon(inside, to: rect) == inside)

        let outside = [CGPoint(x: 200, y: 200), CGPoint(x: 250, y: 200), CGPoint(x: 220, y: 250)]
        #expect(GlobeGeometry.clipPolygon(outside, to: rect).isEmpty)
    }

    @Test func cameraDragWithinCellDoesNotInvalidateChromeObservable() {
        let state = GlobeState(targetLat: 48.2, targetLon: 16.37, initialPrecision: 2, startZoomedOut: false)
        state.setViewport(baseRadius: 200, screenMin: 400, animateIntro: false)
        let chromeInvalidations = Mutex(0)
        let cameraInvalidations = Mutex(0)

        withObservationTracking {
            _ = state.precision
            _ = state.selectedGeohash
            _ = state.baseRadius
        } onChange: {
            chromeInvalidations.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = state.camera.centerLat
            _ = state.camera.centerLon
            _ = state.camera.zoom
        } onChange: {
            cameraInvalidations.withLock { $0 += 1 }
        }

        // Tiny rotation stays within the same precision-2 geohash cell.
        state.rotateBy(dx: 0.5, dy: 0.5)
        #expect(cameraInvalidations.withLock { $0 } == 1)
        #expect(chromeInvalidations.withLock { $0 } == 0)
    }

    @Test func cameraMotionAndFrameDetailTransitionWithoutInvalidatingChromeObservable() {
        // Precision 1 matches autoPrecision at zoom 1.0 (baseRadius 200, screenMin 400),
        // so moving slightly within cell "u" keeps both precision and selectedGeohash stable.
        let state = GlobeState(targetLat: 65.0, targetLon: 20.0, initialPrecision: 1, startZoomedOut: false)
        state.setViewport(baseRadius: 200, screenMin: 400, animateIntro: false)
        let chromeInvalidations = Mutex(0)
        let cameraInvalidations = Mutex(0)

        withObservationTracking {
            _ = state.precision
            _ = state.selectedGeohash
            _ = state.baseRadius
        } onChange: {
            chromeInvalidations.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = state.camera.isInMotion
            _ = state.camera.frameDetail
        } onChange: {
            cameraInvalidations.withLock { $0 += 1 }
        }

        #expect(!state.camera.isInMotion)
        #expect(state.camera.frameDetail == GlobeMotionDetail.full.frame)

        // Tween staying inside cell "u" toggles motion and detail without invalidating chrome.
        state.animateTo(lat: 65.01, lon: 20.01, duration: 0.2)
        #expect(state.camera.isInMotion)
        #expect(state.camera.frameDetail == GlobeMotionDetail.balanced.frame)
        state.tick(1.0)
        state.tick(1.25)
        #expect(!state.camera.isInMotion)
        #expect(state.camera.frameDetail == GlobeMotionDetail.full.frame)

        // Interaction and slow-frame degradation update camera.isInMotion and camera.frameDetail only.
        state.beginInteraction()
        #expect(state.camera.isInMotion)
        #expect(state.camera.frameDetail == GlobeMotionDetail.balanced.frame)

        for frame in 0...GlobeMotionGovernor.frameSampleCount {
            state.tick(2.0 + Double(frame) * 0.04)
        }
        #expect(state.camera.isInMotion)
        #expect(state.camera.frameDetail == GlobeMotionDetail.fast.frame)

        state.endInteraction()
        #expect(!state.camera.isInMotion)
        #expect(state.camera.frameDetail == GlobeMotionDetail.full.frame)

        #expect(cameraInvalidations.withLock { $0 } > 0)
        #expect(chromeInvalidations.withLock { $0 } == 0)
    }
}
