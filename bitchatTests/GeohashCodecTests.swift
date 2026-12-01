import Foundation
import Testing
@testable import bitchat

struct GeohashCodecTests {
    private struct Place {
        let name: String
        let latitude: Double
        let longitude: Double
        let hash: String
        let neighbors: [String]
    }

    /// Eight-character cells and their eight neighbors, N NE E SE S SW W NW.
    /// Frozen from the encoder so a bit-order change cannot pass silently.
    private static let places: [Place] = [
        Place(name: "copenhagen", latitude: 55.6761, longitude: 12.5683, hash: "u3butzxb", neighbors: ["u3butzxc", "u3buwp81", "u3buwp80", "u3buwp2p", "u3butzrz", "u3butzrx", "u3butzx8", "u3butzx9"]),
        Place(name: "reykjavik", latitude: 64.1466, longitude: -21.9426, hash: "ge2kuttc", neighbors: ["ge2kuttf", "ge2kutw4", "ge2kutw1", "ge2kutw0", "ge2kuttb", "ge2kutt8", "ge2kutt9", "ge2kuttd"]),
        Place(name: "sitka", latitude: 57.0531, longitude: -135.3300, hash: "bfpu86pw", neighbors: ["bfpu86px", "bfpu86pz", "bfpu86py", "bfpu86pv", "bfpu86pt", "bfpu86pm", "bfpu86pq", "bfpu86pr"]),
        Place(name: "honolulu", latitude: 21.3069, longitude: -157.8583, hash: "87z9pyg1", neighbors: ["87z9pyg4", "87z9pyg6", "87z9pyg3", "87z9pyg2", "87z9pyg0", "87z9pyfb", "87z9pyfc", "87z9pyff"]),
        Place(name: "sydney", latitude: -33.8688, longitude: 151.2093, hash: "r3gx2f77", neighbors: ["r3gx2f7k", "r3gx2f7s", "r3gx2f7e", "r3gx2f7d", "r3gx2f76", "r3gx2f74", "r3gx2f75", "r3gx2f7h"]),
        Place(name: "ushuaia", latitude: -54.8019, longitude: -68.3030, hash: "4qr2jxx7", neighbors: ["4qr2jxxk", "4qr2jxxs", "4qr2jxxe", "4qr2jxxd", "4qr2jxx6", "4qr2jxx4", "4qr2jxx5", "4qr2jxxh"]),
        Place(name: "nairobi", latitude: -1.2921, longitude: 36.8219, hash: "kzf0tuub", neighbors: ["kzf0tuuc", "kzf0tuv1", "kzf0tuv0", "kzf0tutp", "kzf0tusz", "kzf0tusx", "kzf0tuu8", "kzf0tuu9"]),
        Place(name: "singapore", latitude: 1.3521, longitude: 103.8198, hash: "w21zdqpk", neighbors: ["w21zdqpm", "w21zdqpt", "w21zdqps", "w21zdqpe", "w21zdqp7", "w21zdqp5", "w21zdqph", "w21zdqpj"]),
        Place(name: "mumbai", latitude: 19.0760, longitude: 72.8777, hash: "te7ud2ev", neighbors: ["te7ud2ey", "te7ud2sn", "te7ud2sj", "te7ud2sh", "te7ud2eu", "te7ud2es", "te7ud2et", "te7ud2ew"]),
        Place(name: "london", latitude: 51.5074, longitude: -0.1278, hash: "gcpvj0du", neighbors: ["gcpvj0dv", "gcpvj0ej", "gcpvj0eh", "gcpvj0e5", "gcpvj0dg", "gcpvj0de", "gcpvj0ds", "gcpvj0dt"]),
        Place(name: "quito", latitude: -0.1807, longitude: -78.4678, hash: "6rbnyrj7", neighbors: ["6rbnyrjk", "6rbnyrjs", "6rbnyrje", "6rbnyrjd", "6rbnyrj6", "6rbnyrj4", "6rbnyrj5", "6rbnyrjh"]),
        Place(name: "anchorage", latitude: 61.2181, longitude: -149.9003, hash: "bdvkkbmv", neighbors: ["bdvkkbmy", "bdvkkbqn", "bdvkkbqj", "bdvkkbqh", "bdvkkbmu", "bdvkkbms", "bdvkkbmt", "bdvkkbmw"]),
        Place(name: "cairo", latitude: 30.0444, longitude: 31.2357, hash: "stq4yv3j", neighbors: ["stq4yv3n", "stq4yv3q", "stq4yv3m", "stq4yv3k", "stq4yv3h", "stq4yv2u", "stq4yv2v", "stq4yv2y"]),
        Place(name: "tokyo", latitude: 35.6762, longitude: 139.6503, hash: "xn76cydh", neighbors: ["xn76cydj", "xn76cydm", "xn76cydk", "xn76cyd7", "xn76cyd5", "xn76cy9g", "xn76cy9u", "xn76cy9v"]),
        Place(name: "nyc", latitude: 40.7128, longitude: -74.0060, hash: "dr5regw3", neighbors: ["dr5regw6", "dr5regwd", "dr5regw9", "dr5regw8", "dr5regw2", "dr5regw0", "dr5regw1", "dr5regw4"]),
        Place(name: "capetown", latitude: -33.9249, longitude: 18.4241, hash: "k3vp520j", neighbors: ["k3vp520n", "k3vp520q", "k3vp520m", "k3vp520k", "k3vp520h", "k3vp50pu", "k3vp50pv", "k3vp50py"]),
        Place(name: "lisbon", latitude: 38.7223, longitude: -9.1393, hash: "eycs210v", neighbors: ["eycs210y", "eycs211n", "eycs211j", "eycs211h", "eycs210u", "eycs210s", "eycs210t", "eycs210w"]),
        Place(name: "fiji", latitude: -17.7134, longitude: 178.0650, hash: "ruye5zqg", neighbors: ["ruye5zqu", "ruye5zrh", "ruye5zr5", "ruye5zr4", "ruye5zqf", "ruye5zqd", "ruye5zqe", "ruye5zqs"]),
        Place(name: "samoa", latitude: -13.7590, longitude: -172.1046, hash: "2jt9exm2", neighbors: ["2jt9exm3", "2jt9exm9", "2jt9exm8", "2jt9exjx", "2jt9exjr", "2jt9exjp", "2jt9exm0", "2jt9exm1"]),
        Place(name: "nuuk", latitude: 64.1814, longitude: -51.6941, hash: "fg7jpeve", neighbors: ["fg7jpevs", "fg7jpevu", "fg7jpevg", "fg7jpevf", "fg7jpevd", "fg7jpev6", "fg7jpev7", "fg7jpevk"])
    ]

    @Test func classicVectorMatchesThePublishedGeohash() {
        let hash = Geohash.encode(latitude: 57.64911, longitude: 10.40744, precision: 11)
        #expect(hash == "u4pruydqqvj")
        let center = Geohash.decodeCenter(hash)
        let again = Geohash.encode(latitude: center.lat, longitude: center.lon, precision: 11)
        #expect(again == hash)
    }

    @Test func knownPlacesEncodeToTheirFrozenCells() {
        for place in Self.places {
            let hash = Geohash.encode(latitude: place.latitude, longitude: place.longitude, precision: 8)
            #expect(hash == place.hash, place.name)
        }
    }

    @Test func knownPlacesHaveTheFrozenNeighborRing() {
        for place in Self.places {
            let neighbors = Geohash.neighbors(of: place.hash)
            #expect(neighbors == place.neighbors, place.name)
            #expect(neighbors.count == 8, place.name)
            #expect(Set(neighbors).count == 8, place.name)
        }
    }

    @Test func eachNeighborPointsBackAtTheCell() {
        for place in Self.places {
            for neighbor in place.neighbors {
                let back = Geohash.neighbors(of: neighbor)
                #expect(back.contains(place.hash), "\(place.name) via \(neighbor)")
            }
        }
    }

    @Test func theDecodedCenterReencodesToTheSameCell() {
        for place in Self.places {
            let center = Geohash.decodeCenter(place.hash)
            let again = Geohash.encode(latitude: center.lat, longitude: center.lon, precision: place.hash.count)
            #expect(again == place.hash, place.name)
            let bounds = Geohash.decodeBounds(place.hash)
            #expect(center.lat >= bounds.latMin && center.lat <= bounds.latMax, place.name)
            #expect(center.lon >= bounds.lonMin && center.lon <= bounds.lonMax, place.name)
        }
    }

    @Test func uppercaseDecodesAsTheSameCell() {
        for place in Self.places {
            let upper = place.hash.uppercased()
            #expect(Geohash.isValidGeohash(upper))
            #expect(Geohash.neighbors(of: upper) == place.neighbors, place.name)
            let center = Geohash.decodeCenter(upper)
            let lower = Geohash.decodeCenter(place.hash)
            #expect(center.lat == lower.lat && center.lon == lower.lon, place.name)
        }
    }

    @Test func aShorterPrecisionIsThePrefix() {
        for place in Self.places {
            for precision in 1..<place.hash.count {
                let short = Geohash.encode(
                    latitude: place.latitude,
                    longitude: place.longitude,
                    precision: precision
                )
                #expect(place.hash.hasPrefix(short), "\(place.name) \(precision)")
            }
        }
    }

    @Test func anInvalidCharacterIsNotAShorterCell() {
        let neighbors = Geohash.neighbors(of: "u4pr u")
        #expect(neighbors.isEmpty)
        let bounds = Geohash.decodeBounds("u4pr u")
        #expect(bounds.latMin == -90)
        #expect(bounds.latMax == 90)
        #expect(bounds.lonMin == -180)
        #expect(bounds.lonMax == 180)
        let center = Geohash.decodeCenter("u4pr u")
        #expect(center.lat == 0)
        #expect(center.lon == 0)
    }

    @Test func rejectedAlphabetsDoNotDecodeAsAPrefix() {
        let samples = ["u4pruy!", "u4pruy ", "a", "iiii", "u4pruyl", "u4-pr"]
        for sample in samples {
            #expect(Geohash.isValidGeohash(sample) == false, sample)
            #expect(Geohash.neighbors(of: sample).isEmpty, sample)
            let bounds = Geohash.decodeBounds(sample)
            #expect(bounds.latMin == -90 && bounds.lonMin == -180, sample)
        }
    }

    @Test func anEmptyStringAndATooLongStringAreInvalid() {
        #expect(Geohash.isValidGeohash("") == false)
        #expect(Geohash.neighbors(of: "").isEmpty)
        let tooLong = String(repeating: "u", count: 13)
        #expect(Geohash.isValidGeohash(tooLong) == false)
        #expect(Geohash.neighbors(of: tooLong).isEmpty)
    }

    @Test func zeroPrecisionEncodesEmpty() {
        #expect(Geohash.encode(latitude: 10, longitude: 10, precision: 0) == "")
        #expect(Geohash.encode(latitude: 10, longitude: 10, precision: -3) == "")
    }

    @Test func coordinatesOutsideTheGlobeAreClamped() {
        let north = Geohash.encode(latitude: 120, longitude: 10, precision: 5)
        let pole = Geohash.encode(latitude: 90, longitude: 10, precision: 5)
        #expect(north == pole)
        let east = Geohash.encode(latitude: 10, longitude: 200, precision: 5)
        let edge = Geohash.encode(latitude: 10, longitude: 180, precision: 5)
        #expect(east == edge)
    }

    @Test func cellsOnOppositeSidesOfTheAntimeridianAreNeighbors() {
        let east = Geohash.encode(latitude: 0, longitude: 179.9, precision: 4)
        let west = Geohash.encode(latitude: 0, longitude: -179.9, precision: 4)
        #expect(east == "xbpb")
        #expect(west == "8000")
        #expect(Geohash.neighbors(of: east).contains(west))
        #expect(Geohash.neighbors(of: west).contains(east))
    }

    @Test func theNorthPoleHasFewerNeighborsThanEight() {
        let hash = Geohash.encode(latitude: 90, longitude: 0, precision: 4)
        let neighbors = Geohash.neighbors(of: hash)
        #expect(neighbors.count < 8)
        #expect(neighbors.allSatisfy { $0.count == hash.count })
    }
}
