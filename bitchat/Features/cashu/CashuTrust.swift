import Foundation
import Security
import Tor

// Keep policy values aligned with CashuTrust.kt and the shared vectors.
enum CashuTrust {
    static let maxOffline: TimeInterval = 7 * 24 * 60 * 60
    /// Most ecash held on evidence alone (received attested, not yet swapped at the mint).
    static let offlineCeiling = 5_000
    // Official release keys: https://grapheneos.org/articles/attestation-compatibility-guide
    static let grapheneKeys: Set<String> = [
        "d8f879d10419eddc9fcda6280718be763f6bf12299e1f72df3ea8ad8a8eb7f80",
        "55a2d44103e56d5ec65496399c417987ba77730e6488fc60ba058d09fc3caee3",
        "141d7fc32af7958a416f2661b37cf6f27bfb376fb5ce616aeaa27a82c7a04f74",
        "4e8ee8f717754052198ca6d2d3aaa232e2461b4293c0d6f297e519cc778de093",
        "3f7415ea26f5df5b14ea6d153256071a7a1af9ce7b0970b7311cc463c7ea02c7",
        "0508de44ee00bfb49ece32c418af1896391abde0f05b64f41bc9a2dfb589445b",
        "af4d2c6e62be0fec54f0271b9776ff061dd8392d9f51cf6ab1551d346679e24c",
        "55d3c2323db91bb91f20d38d015e85112d038f6b6b5738fe352c1a80dba57023",
        "f729cab861da1b83fdfab402fc9480758f2ae78ee0b61c1f2137dd1ab7076e86",
        "9e6a8f3e0d761a780179f93acd5721ba1ab7c8c537c7761073c0a754b0e932de",
        "096b8bd6d44527a24ac1564b308839f67e78202185cbff9cfdcb10e63250bc5e",
        "896db2d09d84e1d6bb747002b8a114950b946e5825772a9d48ba7eb01d118c1c",
        "cd7479653aa88208f9f03034810ef9b7b0af8a9d41e2000e458ac403a2acb233",
        "ee0c9dfef6f55a878538b0dbf7e78e3bc3f1a13c8c44839b095fe26dd5fe2842",
        "94df136e6c6aa08dc26580af46f36419b5f9baf46039db076f5295b91aaff230",
        "508d75dea10c5cbc3e7632260fc0b59f6055a8a49dd84e693b6d8899edbb01e4",
        "bc1c0dd95664604382bb888412026422742eb333071ea0b2d19036217d49182f",
        "3efe5392be3ac38afb894d13de639e521675e62571a8a9b3ef9fc8c44fd17fa1",
        "08c860350a9600692d10c8512f7b8e80707757468e8fbfeea2a870c0a83d6031"
    ]

    static func checkPatch(_ value: Int64, includesDay: Bool, now: Date) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let month = includesDay ? value / 100 : value
        let components = DateComponents(year: Int(month / 100), month: Int(month % 100), day: includesDay ? Int(value % 100) : 1)
        guard let date = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day], from: date) == components,
              let cutoff = calendar.date(byAdding: .month, value: -6, to: now),
              let first = calendar.date(from: calendar.dateComponents([.year, .month], from: cutoff)),
              date >= first, date <= now.addingTimeInterval(31 * 86400) else { throw CashuAttestationError.untrustedDevice }
    }
}

struct CashuRevocations: Codable {
    let fetchedAt: Date
    let serials: Set<String>

    func check(serialNumbers: [String], now: Date) throws {
        guard fetchedAt <= now.addingTimeInterval(300), now.timeIntervalSince(fetchedAt) <= CashuTrust.maxOffline else {
            throw CashuAttestationError.staleSecurityData
        }
        guard serials.isDisjoint(with: serialNumbers) else { throw CashuAttestationError.untrustedChain }
    }

    static func parse(_ data: Data, fetchedAt: Date) throws -> CashuRevocations {
        struct List: Decodable { struct Entry: Decodable { let status: String }; let entries: [String: Entry] }
        guard data.count <= 1_048_576 else { throw CashuAttestationError.malformed }
        let list = try JSONDecoder().decode(List.self, from: data)
        var serials = Set<String>()
        for (serial, entry) in list.entries {
            guard (1...128).contains(serial.count), serial.allSatisfy({ "0123456789abcdef".contains($0) }),
                  ["REVOKED", "SUSPENDED"].contains(entry.status) else { throw CashuAttestationError.malformed }
            let normalized = String(serial.drop(while: { $0 == "0" }))
            serials.insert(normalized.isEmpty ? "0" : normalized)
        }
        return CashuRevocations(fetchedAt: fetchedAt, serials: serials)
    }

    static func load() -> CashuRevocations? {
        guard let data = UserDefaults.standard.data(forKey: "cashu.security.v2.revocations") else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    // Called only by /wallet. Verification itself never fetches over the network.
    static func refresh() async throws {
        let url = URL(string: "https://android.googleapis.com/attestation/status")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        // bitchat's reader: through Tor while bitchat is set to use it, directly otherwise. It follows no redirect and stops at 1 MB.
        if NetworkActivationService.persistedTorPreference() { _ = await CashuTor.ready(within: 15) }
        let (data, response) = try await BoundedHTTPDataReader.fetchResponse(request: request, using: TorURLSession.shared, context: .cashu, maximumBytes: 1_048_576)
        guard response.statusCode == 200, response.url == url else { throw CashuAttestationError.staleSecurityData }
        let snapshot = try parse(data, fetchedAt: Date())
        UserDefaults.standard.set(try JSONEncoder().encode(snapshot), forKey: "cashu.security.v2.revocations")
    }
}

struct CashuAppleAuth {
    let rpID: Data
    let counter: UInt32
    let credential: Data?
    let extensions: [CBOR.Key: CBOR]

    init(_ data: Data, enrollment: Bool, development: Bool = false) throws {
        let bytes = [UInt8](data)
        // Flags: attested credential data (0x40) is required at enrollment. The extension flag is not
        // relied on; whatever follows the fixed part is read as the extension map.
        guard (37...16_384).contains(bytes.count), !enrollment || bytes[32] & 0x40 != 0 else { throw CashuAttestationError.malformed }
        rpID = Data(bytes[0..<32])
        counter = bytes[33..<37].reduce(0) { $0 << 8 | UInt32($1) }
        var offset = enrollment ? 87 : 37
        if enrollment {
            let aaguid = Data(bytes.count >= 87 ? bytes[37..<53] : [])
            guard bytes.count >= 87, counter == 0,
                  aaguid == Data("appattest".utf8) + Data(repeating: 0, count: 7) || (development && aaguid == Data("appattestdevelop".utf8)),
                  bytes[53] == 0, bytes[54] == 32,
                  case .map(let cose)? = CBOR.read(bytes, &offset, depth: 0),
                  case .unsigned(2)? = cose[.number(1)], case .negative(-7)? = cose[.number(3)],
                  case .unsigned(1)? = cose[.number(-1)], case .bytes(let x)? = cose[.number(-2)],
                  case .bytes(let y)? = cose[.number(-3)], x.count == 32, y.count == 32 else { throw CashuAttestationError.malformed }
            credential = Data(bytes[55..<87])
        } else { credential = nil }
        if offset == bytes.count { extensions = [:]; return }
        guard case .map(let extensions)? = CBOR.read(bytes, &offset, depth: 0), offset == bytes.count else { throw CashuAttestationError.malformed }
        self.extensions = extensions
    }

    func checkRelease(minVersion: Int64) throws {
        // Signed by Apple: the code-signing validation category as four little-endian bytes
        // (2 TestFlight, 3 development, 4 App Store) and the bundle build number as text.
        guard case .bytes(let category)? = extensions["apple_validation_category_01"],
              [[2, 0, 0, 0], [4, 0, 0, 0]].contains([UInt8](category)),
              case .text(let version)? = extensions["apple_bundle_version_01"],
              !version.isEmpty, version.allSatisfy({ "0123456789".contains($0) }),
              let number = Int64(version), number >= minVersion else { throw CashuAttestationError.unknownApp }
    }
}
