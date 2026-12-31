//
// GlobeWorldData.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// A polygon ring or polyline on the globe, with projection terms, bounding cap,
/// and per-edge longitude deltas prepared once at load time.
struct GlobeRing: Sendable {
    let lats: [Double]
    let lons: [Double]
    let terms: [GlobeMath.Terms]
    /// Pre-normalized longitude deltas (`lons[i] - lons[prev]`) in `[-180, 180]`.
    let edgeDLon: [Double]
    let minLat: Double
    let maxLat: Double
    /// Longitude bounds of the vertices. Valid as a reject box only when
    /// `crossesAntimeridian` is false; a ring that jumps the ±180° seam
    /// stores the raw min/max and must still walk every edge.
    let minLon: Double
    let maxLon: Double
    /// True when any edge takes the long way in raw longitude, i.e. the
    /// ring crosses the antimeridian.
    let crossesAntimeridian: Bool
    /// True when the ring encloses a pole (`|sum(edgeDLon)| > 180°`, e.g. Antarctica).
    let wrapsPole: Bool
    /// Unit-sphere bounding cap center and horizon cull threshold. If
    /// `dot(cameraUnit, cap) < capCullThreshold`, every vertex is strictly on
    /// the far side of the globe and the ring can be skipped in O(1).
    let capX: Double
    let capY: Double
    let capZ: Double
    let capCullThreshold: Double

    var count: Int { lats.count }

    init(lats: [Double], lons: [Double]) {
        self.lats = lats
        self.lons = lons
        let n = min(lats.count, lons.count)
        var builtTerms: [GlobeMath.Terms] = []
        builtTerms.reserveCapacity(n)
        var builtEdgeDLon = Array(repeating: 0.0, count: n)
        var minLatVal = Double.greatestFiniteMagnitude
        var maxLatVal = -Double.greatestFiniteMagnitude
        var minLonVal = Double.greatestFiniteMagnitude
        var maxLonVal = -Double.greatestFiniteMagnitude
        var crossesAntimeridianVal = false
        var dLonSum = 0.0
        var sumX = 0.0
        var sumY = 0.0
        var sumZ = 0.0

        for i in 0..<n {
            let lat = lats[i]
            let lon = lons[i]
            if lat < minLatVal { minLatVal = lat }
            if lat > maxLatVal { maxLatVal = lat }
            if lon < minLonVal { minLonVal = lon }
            if lon > maxLonVal { maxLonVal = lon }
            let t = GlobeMath.Terms(lat: lat, lon: lon)
            builtTerms.append(t)
            sumX += t.cosLat * t.cosLon
            sumY += t.cosLat * t.sinLon
            sumZ += t.sinLat

            let prev = i == 0 ? n - 1 : i - 1
            let rawDLon = lon - lons[prev]
            if abs(rawDLon) > 180.0 { crossesAntimeridianVal = true }
            let dLon = GlobeMath.normalizeLon(rawDLon)
            builtEdgeDLon[i] = dLon
            dLonSum += dLon
        }

        self.terms = builtTerms
        self.edgeDLon = builtEdgeDLon
        self.minLat = n > 0 ? minLatVal : 0
        self.maxLat = n > 0 ? maxLatVal : 0
        self.minLon = n > 0 ? minLonVal : 0
        self.maxLon = n > 0 ? maxLonVal : 0
        self.crossesAntimeridian = crossesAntimeridianVal
        self.wrapsPole = abs(dLonSum) > 180.0

        let len = (sumX * sumX + sumY * sumY + sumZ * sumZ).squareRoot()
        if n > 0 && len > 1e-6 {
            let cx = sumX / len
            let cy = sumY / len
            let cz = sumZ / len
            var minDot = 1.0
            for t in builtTerms {
                let d = cx * (t.cosLat * t.cosLon) + cy * (t.cosLat * t.sinLon) + cz * t.sinLat
                if d < minDot { minDot = d }
            }
            self.capX = cx
            self.capY = cy
            self.capZ = cz
            if minDot > 0.1 {
                let sinAlpha = max(0.0, 1.0 - minDot * minDot).squareRoot()
                self.capCullThreshold = -sinAlpha - 0.02
            } else {
                // Wide continental/polar ring: never cull by cap.
                self.capCullThreshold = -2.0
            }
        } else {
            self.capX = 0
            self.capY = 0
            self.capZ = 0
            self.capCullThreshold = -2.0
        }
    }
}

struct GlobeCity: Sendable {
    let name: String
    let rank: Int
    let capital: Bool
    let megacity: Bool
    /// The position, kept only as the projection terms the renderer reads.
    let terms: GlobeMath.Terms

    init(name: String, lat: Double, lon: Double, rank: Int, capital: Bool, megacity: Bool) {
        self.name = name
        self.rank = rank
        self.capital = capital
        self.megacity = megacity
        self.terms = GlobeMath.Terms(lat: lat, lon: lon)
    }
}

/// The bundled Natural Earth geometry (public domain) the globe draws: 110m land
/// polygons, admin-0 boundary lines and 50m populated places. The files are the
/// same ones the Android picker ships.
struct GlobeWorldData: Sendable {
    let land: [GlobeRing]
    let borders: [GlobeRing]
    let cities: [GlobeCity]

    /// Parsed on first access; callers load it off the main thread.
    static let bundled = GlobeWorldData(bundle: .main)

    init(land: [GlobeRing], borders: [GlobeRing], cities: [GlobeCity]) {
        self.land = land
        self.borders = borders
        self.cities = cities
            .enumerated()
            .sorted { lhs, rhs in
                if lhs.element.rank != rhs.element.rank {
                    return lhs.element.rank < rhs.element.rank
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private init(bundle: Bundle) {
        func data(_ name: String) -> Data? {
            if let url = bundle.url(forResource: name, withExtension: "geojson.zlib"),
               let compressed = try? Data(contentsOf: url) {
                return Self.decompress(compressed)
            }
            return bundle.url(forResource: name, withExtension: "geojson").flatMap { try? Data(contentsOf: $0) }
        }
        self.init(
            land: data("world_land").map(Self.parseLand) ?? [],
            borders: data("world_borders").map(Self.parseBorders) ?? [],
            cities: data("world_cities").map(Self.parseCities) ?? []
        )
    }

    /// Inflates raw-deflate (`.zlib`) compressed Globe GeoJSON resources.
    static func decompress(_ data: Data) -> Data? {
        try? (data as NSData).decompressed(using: .zlib) as Data
    }

    /// Polygon and MultiPolygon geometries; every ring (outer and holes) becomes one entry.
    static func parseLand(_ data: Data) -> [GlobeRing] {
        var rings: [GlobeRing] = []
        for geometry in geometries(data) {
            switch geometry["type"] as? String {
            case "Polygon":
                appendRings(geometry["coordinates"], minimumPoints: 3, to: &rings)
            case "MultiPolygon":
                for polygon in geometry["coordinates"] as? [Any] ?? [] {
                    appendRings(polygon, minimumPoints: 3, to: &rings)
                }
            default:
                continue
            }
        }
        return rings
    }

    /// LineString and MultiLineString geometries.
    static func parseBorders(_ data: Data) -> [GlobeRing] {
        var lines: [GlobeRing] = []
        for geometry in geometries(data) {
            switch geometry["type"] as? String {
            case "LineString":
                appendRings([geometry["coordinates"] as Any], minimumPoints: 2, to: &lines)
            case "MultiLineString":
                appendRings(geometry["coordinates"], minimumPoints: 2, to: &lines)
            default:
                continue
            }
        }
        return lines
    }

    /// `{"cities": [{"n": name, "r": rank, "cap": 0|1, "mega": 0|1, "lat": .., "lon": ..}]}`
    static func parseCities(_ data: Data) -> [GlobeCity] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["cities"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let name = entry["n"] as? String,
                  let lat = (entry["lat"] as? NSNumber)?.doubleValue,
                  let lon = (entry["lon"] as? NSNumber)?.doubleValue,
                  let rank = (entry["r"] as? NSNumber)?.intValue else { return nil }
            return GlobeCity(
                name: name,
                lat: lat,
                lon: lon,
                rank: rank,
                capital: (entry["cap"] as? NSNumber)?.intValue == 1,
                megacity: (entry["mega"] as? NSNumber)?.intValue == 1
            )
        }
    }

    private static func geometries(_ data: Data) -> [[String: Any]] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return root["geometries"] as? [[String: Any]] ?? []
    }

    /// GeoJSON positions are [lon, lat].
    private static func appendRings(_ ringsJSON: Any?, minimumPoints: Int, to out: inout [GlobeRing]) {
        for ring in ringsJSON as? [Any] ?? [] {
            guard let points = ring as? [[NSNumber]], points.count >= minimumPoints else { continue }
            let valid = points.filter { $0.count >= 2 }
            guard valid.count >= minimumPoints else { continue }
            out.append(GlobeRing(lats: valid.map { $0[1].doubleValue }, lons: valid.map { $0[0].doubleValue }))
        }
    }
}
