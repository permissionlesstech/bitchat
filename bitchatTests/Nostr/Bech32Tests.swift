import BitNostrCore
import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct Bech32Tests {
    // https://github.com/nostr-protocol/nips/blob/master/19.md#examples
    private let publicKeyHex = "7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e"
    private let npub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"

    @Test
    func encodesNIP19PublicKey() throws {
        let publicKey = try #require(Data(hexString: publicKeyHex))

        #expect(try Bech32.encode(hrp: "npub", data: publicKey) == npub)
    }

    @Test
    func decodesNIP19PublicKey() throws {
        let decoded = try Bech32.decode(npub)

        #expect(decoded.hrp == "npub")
        #expect(decoded.data.hexEncodedString() == publicKeyHex)
    }

    @Test
    func rejectsModifiedChecksum() {
        let corruptedNpub = String(npub.dropLast()) + "q"

        #expect(throws: Bech32.Bech32Error.invalidChecksum) {
            try Bech32.decode(corruptedNpub)
        }
    }

    @Test
    func decodesUppercaseNpubAndValidBIP173Vectors() throws {
        let decoded = try Bech32.decode(npub.uppercased())
        #expect(decoded.hrp == "npub")
        #expect(decoded.data.hexEncodedString() == publicKeyHex)

        let vectors = [
            "A12UEL5L",
            "a12uel5l",
            "an83characterlonghumanreadablepartthatcontainsthenumber1andtheexcludedcharactersbio1tt5tgs",
            "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw",
            "11qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqc8247j",
            "?1ezyfcl"
        ]
        for vector in vectors {
            let result = try Bech32.decode(vector)
            #expect(result.hrp == result.hrp.lowercased())
        }
    }

    @Test
    func rejectsInvalidBIP173VectorsAndMixedCase() {
        let invalidFormat = [
            "an84characterslonghumanreadablepartthatcontainsthenumber1andtheexcludedcharactersbio1569pvx",
            "pzry9x0s0muk",
            "1pzry9x0s0muk",
            "Npub" + npub.dropFirst(4),
            "NPUB" + npub.dropFirst(4),
            "npub1" + npub.dropFirst(5).uppercased(),
            "A12uel5l",
            "a12UEL5L"
        ]
        for vector in invalidFormat {
            #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decode(vector) }
        }

        for vector in ["\u{20}1nwldj5", "\u{7f}1axkwrx", "\u{80}1eym55h", "x1b4n0q5v", "de1lg7wt\u{ff}", "a1b"] {
            #expect(throws: Bech32.Bech32Error.invalidCharacter) { try Bech32.decode(vector) }
        }

        for vector in ["li1dgmt3", "A1G7SGD8", "a1q"] {
            #expect(throws: Bech32.Bech32Error.invalidChecksum) { try Bech32.decode(vector) }
        }
    }

    @Test
    func rejectsNonZeroPaddingAndIncompleteTrailingGroups() throws {
        for padding in UInt8(1)...UInt8(15) {
            let malleated = try #require(Self.malleatedNpub(npub, padding: padding))
            #expect(malleated != npub)
            #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decode(malleated) }
        }

        for payload: [UInt8] in [[0], [0, 0, 0], [0, 1]] {
            let encoded = Self.encodeRaw(hrp: "npub", values: payload)
            #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decode(encoded) }
        }
    }

    static func malleatedNpub(_ npub: String, padding: UInt8 = 1) -> String? {
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
        let dataBytes = Array(npub.dropFirst(5).dropLast(6).utf8)
        guard dataBytes.count == 52 else { return nil }
        var values = dataBytes.compactMap { charset.firstIndex(of: $0).map(UInt8.init) }
        guard values.count == 52 else { return nil }
        values[51] |= padding
        return encodeRaw(hrp: "npub", values: values)
    }

    static func encodeRaw(hrp: String, values: [UInt8]) -> String {
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
        let hrpBytes = Array(hrp.lowercased().utf8)
        let generators = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var chk = 1
        func step(_ v: UInt8) {
            let b = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ Int(v)
            for i in 0..<5 where (b & (1 << i)) != 0 { chk ^= generators[i] }
        }
        hrpBytes.forEach { step($0 >> 5) }
        step(0)
        hrpBytes.forEach { step($0 & 31) }
        values.forEach(step)
        for _ in 0..<6 { step(0) }
        let polymod = chk ^ 1
        let checksum = (0..<6).map { UInt8((polymod >> (25 - $0 * 5)) & 31) }
        let body = (values + checksum).map { charset[Int($0)] }
        return String(bytes: hrpBytes + [UInt8(ascii: "1")] + body, encoding: .ascii) ?? ""
    }
}
