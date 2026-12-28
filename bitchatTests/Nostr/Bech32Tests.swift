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
}
