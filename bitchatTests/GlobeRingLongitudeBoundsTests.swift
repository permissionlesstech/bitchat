import Testing
@testable import bitchat

struct GlobeRingLongitudeBoundsTests {
    @Test func nonCrossingRingRejectsLongitudeOutsideVertexSpan() {
        let ring = GlobeRing(lats: [-10, -10, 10, 10], lons: [-10, 10, 10, -10])
        #expect(!ring.crossesAntimeridian)
        #expect(GlobeGeometry.ringContains(ring, lat: 0, lon: 0))
        #expect(!GlobeGeometry.ringContains(ring, lat: 0, lon: 40))
    }

    @Test func antimeridianRingStillUsesEdgeWalk() {
        let ring = GlobeRing(lats: [-10, -10, 10, 10], lons: [170, -170, -170, 170])
        #expect(ring.crossesAntimeridian)
        #expect(GlobeGeometry.ringContains(ring, lat: 0, lon: 180))
        #expect(GlobeGeometry.ringContains(ring, lat: 0, lon: -175))
        #expect(!GlobeGeometry.ringContains(ring, lat: 0, lon: 0))
    }

    @Test func easternAntimeridianRingAcceptsLongitude180() {
        // Bundled eastern Chukotka is stored west of +180, so a raw bounds
        // check rejected the same meridian written as 180.
        let ring = GlobeRing(lats: [66, 66, 67, 67], lons: [-180, -169.9, -169.9, -180])
        #expect(!ring.crossesAntimeridian)
        #expect(GlobeGeometry.ringContains(ring, lat: 66.5, lon: 180))
        #expect(GlobeGeometry.ringContains(ring, lat: 66.5, lon: -175))
    }
}
