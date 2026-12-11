import Testing
import Foundation
@testable import bitchat

struct LocationChannelsTests {
    @Test func geohashEncoderPrecisionMapping() {
        // Sanity: known coords (Statue of Liberty approx)
        let lat = 40.6892
        let lon = -74.0445
        let block = Geohash.encode(latitude: lat, longitude: lon, precision: GeohashChannelLevel.block.precision)
        let neighborhood = Geohash.encode(latitude: lat, longitude: lon, precision: GeohashChannelLevel.neighborhood.precision)
        let city = Geohash.encode(latitude: lat, longitude: lon, precision: GeohashChannelLevel.city.precision)
        let region = Geohash.encode(latitude: lat, longitude: lon, precision: GeohashChannelLevel.province.precision)
        let country = Geohash.encode(latitude: lat, longitude: lon, precision: GeohashChannelLevel.region.precision)
        
        #expect(block.count == 7)
        #expect(neighborhood.count == 6)
        #expect(city.count == 5)
        #expect(region.count == 4)
        #expect(country.count == 2)
        
        // All prefixes must match progressively
        #expect(block.hasPrefix(neighborhood))
        #expect(neighborhood.hasPrefix(city))
        #expect(city.hasPrefix(region))
        #expect(region.hasPrefix(country))
    }

    @Test func nostrGeohashFilterEncoding() throws {
        let gh = "u4pruy"
        let filter = NostrFilter.geohashEphemeral(gh)
        let data = try JSONEncoder().encode(filter)
        let json = String(data: data, encoding: .utf8) ?? ""
        // Expect kinds includes 20000 and tag filter '#g':[gh]
        #expect(json.contains("20000"))
        #expect(json.contains("\"#g\":[\"\(gh)\"]"))
    }

    @Test func perGeohashIdentityDeterministic() throws {
        // Derive twice for same geohash; should be identical
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let gh = "u4pruy"
        let id1 = try idBridge.deriveIdentity(forGeohash: gh)
        let id2 = try idBridge.deriveIdentity(forGeohash: gh)
        #expect(id1.publicKeyHex == id2.publicKeyHex)
    }

    @Test func geohashNeighborsNearPoleSkipOutOfBoundsCells() {
        let nearPole = Geohash.encode(latitude: 89.9999, longitude: 0.0, precision: 8)
        let neighbors = Geohash.neighbors(of: nearPole)

        #expect(neighbors.isEmpty == false)
        #expect(neighbors.count < 8)
    }

    @Test func geohashNeighborsRejectInvalidBytesAndKeepHighPrecision() {
        #expect(Geohash.neighbors(of: "") == [])
        #expect(Geohash.neighbors(of: "!!!") == [])
        #expect(Geohash.neighbors(of: "u4pr!!") == [])
        #expect(Geohash.neighbors(of: "u4aru") == [])
        #expect(Geohash.neighbors(of: "u4pruydqqvj12!") == [])

        let p13 = Geohash.neighbors(of: "u4pruydqqvj12")
        #expect(p13.count == 8)
        #expect(p13.allSatisfy { $0.count == 13 })

        let pole22 = String(repeating: "z", count: 22)
        let pole22Neighbors = Geohash.neighbors(of: pole22)
        #expect(pole22Neighbors.count == 5)
        #expect(!pole22Neighbors.contains(pole22))
    }

    @Test func geohashDecodeBoundsDoesNotTruncateInvalidCharactersToShorterCell() {
        #expect(Geohash.decodeCenterIfValid("") == nil)
        #expect(Geohash.decodeCenterIfValid("!!!") == nil)
        #expect(Geohash.decodeCenterIfValid("u4pr!!") == nil)
        #expect(Geohash.decodeCenterIfValid("u4aru") == nil)

        let upper = Geohash.decodeCenterIfValid("U4PRU")
        let lower = Geohash.decodeCenterIfValid("u4pru")
        #expect(upper?.lat == lower?.lat)
        #expect(upper?.lon == lower?.lon)
        #expect(Geohash.decodeCenterIfValid("u4pruydqqvj12") != nil)

        let corrupted = Geohash.decodeBounds("u4pr!!")
        #expect(corrupted.latMin == -90.0)
        #expect(corrupted.latMax == 90.0)
        #expect(corrupted.lonMin == -180.0)
        #expect(corrupted.lonMax == 180.0)
    }
}
