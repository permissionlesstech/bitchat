import Testing
@testable import bitchat

struct DerivedGeohashIdentityCacheTests {
    @Test func recordKeepsTheNewestWhenTheCapIsHit() {
        var cache = DerivedGeohashIdentityCache(capacity: 2)
        cache.record(pubkeyHex: "AA", geohash: "u4pruy")
        cache.record(pubkeyHex: "bb", geohash: "u4pruz")
        cache.record(pubkeyHex: "CC", geohash: "u4prv0")
        #expect(cache.geohash(forPubkeyHex: "aa") == nil)
        #expect(cache.geohash(forPubkeyHex: "bb") == "u4pruz")
        #expect(cache.geohash(forPubkeyHex: "cc") == "u4prv0")
        #expect(cache.count == 2)
    }

    @Test func updatingAnExistingPubkeyDoesNotEvict() {
        var cache = DerivedGeohashIdentityCache(capacity: 2)
        cache.record(pubkeyHex: "aa", geohash: "u4pruy")
        cache.record(pubkeyHex: "bb", geohash: "u4pruz")
        cache.record(pubkeyHex: "aa", geohash: "u4prv1")
        #expect(cache.geohash(forPubkeyHex: "aa") == "u4prv1")
        #expect(cache.geohash(forPubkeyHex: "bb") == "u4pruz")
    }

    @Test func blankInputIsIgnored() {
        var cache = DerivedGeohashIdentityCache(capacity: 2)
        cache.record(pubkeyHex: "  ", geohash: "u4pruy")
        cache.record(pubkeyHex: "aa", geohash: " ")
        #expect(cache.count == 0)
    }

    @Test func compactionKeepsTheLiveTail() {
        var cache = DerivedGeohashIdentityCache(capacity: 2)
        for index in 0..<40 {
            cache.record(pubkeyHex: String(format: "%02x", index), geohash: "g\(index)")
        }
        #expect(cache.count == 2)
        #expect(cache.geohash(forPubkeyHex: String(format: "%02x", 38)) == "g38")
        #expect(cache.geohash(forPubkeyHex: String(format: "%02x", 39)) == "g39")
    }
}
