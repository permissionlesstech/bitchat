import Foundation
import Testing
@testable import PushGatewayCore

struct HexTests {
    @Test func roundTripAndRejectionMatchTheOldRules() {
        let bytes = Data((0..<64).map { UInt8($0) })
        let encoded = Hex.encode(bytes)
        #expect(encoded == bytes.map { String(format: "%02x", $0) }.joined())
        #expect(Hex.decode(encoded) == bytes)
        #expect(Hex.decode(encoded.uppercased()) == bytes)
        #expect(Hex.decode("") == Data())
        #expect(Hex.decode("abc") == nil)
        #expect(Hex.decode("zz") == nil)
        #expect(NIP98Verifier.hexData(encoded) == bytes)
    }
}
