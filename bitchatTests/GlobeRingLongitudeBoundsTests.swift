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
}
