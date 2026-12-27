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
    func encodesUppercaseHRPToCanonicalLowercaseAndRejectsInvalidHRP() throws {
        let publicKey = try #require(Data(hexString: publicKeyHex))

        #expect(try Bech32.encode(hrp: "NPUB", data: publicKey) == npub)
        #expect(throws: Bech32.Bech32Error.invalidFormat) {
            try Bech32.encode(hrp: "", data: publicKey)
        }
        #expect(throws: Bech32.Bech32Error.invalidCharacter) {
            try Bech32.encode(hrp: "npub ", data: publicKey)
        }
    }

    @Test
    func decodesLongTLVWithNilMaxLengthAndEnforcesStrictNpubHelper() throws {
        let nprofile = "nprofile1qqs8ul5ug253hlh3n75jne0a5xmjur4urfxpzst88cnegg6ds6ka7nspzamhxue69uhhyetvv9ujuetcv9khqmr99e3k7mg3lnphh"
        let nsec63 = "nsec10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qw6eqda"
        let npub31 = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dmup82t8f"

        #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decode(nprofile) }
        #expect(try Bech32.decode(nprofile, maxLength: nil).hrp == "nprofile")

        #expect(try Bech32.decodeNpub(npub).hexEncodedString() == publicKeyHex)
        #expect(try Bech32.decodeNpub(npub.uppercased()).hexEncodedString() == publicKeyHex)
        for invalid in [
            "Npub" + npub.dropFirst(4),
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8pl6x5k6",
            nsec63,
            npub31
        ] {
            #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decodeNpub(invalid) }
        }
    }

    @Test
    func decodesLegacyNpubForMigrationWhileRejectingMalformedInputs() throws {
        let padded = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma80appa5s"
        let mixed = "Npub" + npub.dropFirst(4)
        let mixedAndPadded = "Npub" + padded.dropFirst(4)
        let nsec63 = "nsec10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qw6eqda"
        let npub31 = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dmup82t8f"
        let badChecksum = String(npub.dropLast()) + "q"

        for legacy in [padded, mixed, mixedAndPadded] {
            #expect(try Bech32.decodeLegacyNpub(legacy).hexEncodedString() == publicKeyHex)
        }
        #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decodeLegacyNpub(nsec63) }
        #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decodeLegacyNpub(npub31) }
        #expect(throws: Bech32.Bech32Error.invalidChecksum) { try Bech32.decodeLegacyNpub(badChecksum) }
    }

    @Test
    func rejectsNonZeroPaddingAndIncompleteTrailingGroups() {
        let nonZeroPadding = [
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8pl6x5k6",
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8z3fnzc9",
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8ydxs8yj",
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8guckd44",
            "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma80appa5s"
        ]
        for malleated in nonZeroPadding {
            #expect(malleated != npub)
            #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decode(malleated) }
        }

        for encoded in ["npub1q98xxwe", "npub1qqqadrp06", "npub1qpgvyghm"] {
            #expect(throws: Bech32.Bech32Error.invalidFormat) { try Bech32.decode(encoded) }
        }
    }
}
