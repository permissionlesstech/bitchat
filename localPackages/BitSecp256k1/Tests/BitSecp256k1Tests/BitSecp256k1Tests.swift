import BitSecp256k1
import Foundation
import XCTest

final class BitSecp256k1Tests: XCTestCase {
    private func hexData(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                bytes.append(byte)
            }
            idx = next
        }
        return Data(bytes)
    }

    /// Official BIP-340 test vector #0.
    func test_bip340Vector0() throws {
        let seckey = hexData("0000000000000000000000000000000000000000000000000000000000000003")
        let expectedPub = hexData("F9308A019258C31049344F85F89D5229B531C845836F99B08601F113BCE036F9")
        let aux = hexData("0000000000000000000000000000000000000000000000000000000000000000")
        let msg = [UInt8](hexData("0000000000000000000000000000000000000000000000000000000000000000"))
        let expectedSig = hexData(
            "E907831F80848D1069A5371B402410364BDF1C5F8307B0084C55F1CE2DCA8215" +
            "25F66A4A85EA8B71E482A74F382D2CE5EBEEE8FDB2172F477DF4900D310536C0"
        )

        let key = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: seckey)
        XCTAssertEqual(key.xonlyPublicKey, expectedPub)

        let sig = try key.sign(message: msg, auxiliaryRand: [UInt8](aux))
        XCTAssertEqual(sig, expectedSig)
        XCTAssertTrue(BitSecp256k1.verifySchnorr(signature: sig, message: msg, xonlyPublicKey: expectedPub))

        var tamperedMsg = msg
        tamperedMsg[0] ^= 0x01
        XCTAssertFalse(BitSecp256k1.verifySchnorr(signature: sig, message: tamperedMsg, xonlyPublicKey: expectedPub))
    }

    /// Official BIP-340 test vector #1.
    func test_bip340Vector1() throws {
        let seckey = hexData("B7E151628AED2A6ABF7158809CF4F3C762E7160F38B4DA56A784D9045190CFEF")
        let expectedPub = hexData("DFF1D77F2A671C5F36183726DB2341BE58FEAE1DA2DECED843240F7B502BA659")
        let aux = hexData("0000000000000000000000000000000000000000000000000000000000000001")
        let msg = [UInt8](hexData("243F6A8885A308D313198A2E03707344A4093822299F31D0082EFA98EC4E6C89"))
        let expectedSig = hexData(
            "6896BD60EEAE296DB48A229FF71DFE071BDE413E6D43F917DC8DCF8C78DE3341" +
            "8906D11AC976ABCCB20B091292BFF4EA897EFCB639EA871CFA95F6DE339E4B0A"
        )

        let key = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: seckey)
        XCTAssertEqual(key.xonlyPublicKey, expectedPub)
        let sig = try key.sign(message: msg, auxiliaryRand: [UInt8](aux))
        XCTAssertEqual(sig, expectedSig)
        XCTAssertTrue(BitSecp256k1.verifySchnorr(signature: sig, message: msg, xonlyPublicKey: expectedPub))
    }

    func test_ecdhCompressedSymmetryAndParity() throws {
        let alice = try BitSecp256k1.SchnorrPrivateKey()
        let bob = try BitSecp256k1.SchnorrPrivateKey()

        let aliceEven = Data([0x02]) + alice.xonlyPublicKey
        let bobEven = Data([0x02]) + bob.xonlyPublicKey

        let sharedAB = try BitSecp256k1.ecdhCompressed(
            privateKey: alice.dataRepresentation,
            compressedPublicKey: bobEven
        )
        XCTAssertEqual(sharedAB.count, 33)
        XCTAssertTrue(sharedAB[0] == 0x02 || sharedAB[0] == 0x03)

        let sharedBAEven = try BitSecp256k1.ecdhCompressed(
            privateKey: bob.dataRepresentation,
            compressedPublicKey: aliceEven
        )
        let aliceOdd = Data([0x03]) + alice.xonlyPublicKey
        let sharedBAOdd = try BitSecp256k1.ecdhCompressed(
            privateKey: bob.dataRepresentation,
            compressedPublicKey: aliceOdd
        )
        // Regardless of alice/bob original Y parity, one of even/odd x-only lifts
        // shares the exact X coordinate (or exact point) with sharedAB.
        XCTAssertTrue(
            sharedAB.dropFirst() == sharedBAEven.dropFirst() ||
            sharedAB.dropFirst() == sharedBAOdd.dropFirst()
        )
    }

    func test_invalidKeysRejected() {
        XCTAssertThrowsError(try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: Data(repeating: 0, count: 32)))
        XCTAssertThrowsError(try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: Data(repeating: 1, count: 31)))
        XCTAssertFalse(BitSecp256k1.verifySchnorr(
            signature: Data(repeating: 0, count: 64),
            message: [UInt8](repeating: 0, count: 32),
            xonlyPublicKey: Data(repeating: 0, count: 32)
        ))
    }

    func test_ecdhXOnlySymmetryAndValidation() throws {
        let alice = try BitSecp256k1.SchnorrPrivateKey()
        let bob = try BitSecp256k1.SchnorrPrivateKey()

        let ab = try BitSecp256k1.ecdhXOnly(
            privateKey: alice.dataRepresentation,
            xonlyPublicKey: bob.xonlyPublicKey
        )
        let ba = try BitSecp256k1.ecdhXOnly(
            privateKey: bob.dataRepresentation,
            xonlyPublicKey: alice.xonlyPublicKey
        )
        XCTAssertEqual(ab.count, 32)
        XCTAssertEqual(ab, ba)

        XCTAssertThrowsError(try BitSecp256k1.ecdhXOnly(
            privateKey: Data(repeating: 0, count: 32),
            xonlyPublicKey: bob.xonlyPublicKey
        ))
        XCTAssertThrowsError(try BitSecp256k1.ecdhXOnly(
            privateKey: alice.dataRepresentation,
            xonlyPublicKey: Data(repeating: 0xFF, count: 32)
        ))
    }

    func test_bdhkePointAndScalarOperations() throws {
        let sk1 = hexData("0000000000000000000000000000000000000000000000000000000000000003")
        let sk2 = hexData("0000000000000000000000000000000000000000000000000000000000000005")
        let skSum = hexData("0000000000000000000000000000000000000000000000000000000000000008")
        let skProd = hexData("000000000000000000000000000000000000000000000000000000000000000F")

        XCTAssertTrue(BitSecp256k1.isValidPrivateKey(sk1))
        XCTAssertFalse(BitSecp256k1.isValidPrivateKey(Data(repeating: 0, count: 32)))
        XCTAssertFalse(BitSecp256k1.isValidPrivateKey(Data(repeating: 1, count: 31)))

        let pk1 = try BitSecp256k1.publicKeyFromPrivateKey(sk1)
        let pk2 = try BitSecp256k1.publicKeyFromPrivateKey(sk2)
        let pkSumExpected = try BitSecp256k1.publicKeyFromPrivateKey(skSum)
        let pkProdExpected = try BitSecp256k1.publicKeyFromPrivateKey(skProd)

        XCTAssertEqual(pk1.count, 33)
        XCTAssertTrue(BitSecp256k1.isValidCompressedPublicKey(pk1))
        XCTAssertFalse(BitSecp256k1.isValidCompressedPublicKey(Data(repeating: 0, count: 33)))
        XCTAssertFalse(BitSecp256k1.isValidCompressedPublicKey(Data([0x04]) + Data(repeating: 1, count: 32)))

        // Uncompressed serialization starts with 0x04 and preserves the X coordinate.
        let uncomp = try BitSecp256k1.publicKeyUncompressed(pk1)
        XCTAssertEqual(uncomp.count, 65)
        XCTAssertEqual(uncomp[0], 0x04)
        XCTAssertEqual(uncomp[1..<33], pk1[1..<33])

        // Point addition: 3*G + 5*G == 8*G
        let combined = try BitSecp256k1.publicKeyCombine([pk1, pk2])
        XCTAssertEqual(combined, pkSumExpected)

        // Point scalar multiplication: 5 * (3*G) == 15*G
        let tweaked = try BitSecp256k1.publicKeyTweakMul(pk1, scalar: sk2)
        XCTAssertEqual(tweaked, pkProdExpected)

        // Negation flips compressed parity byte and cancels back to point at infinity (rejected by combine).
        let negPk1 = try BitSecp256k1.publicKeyNegate(pk1)
        XCTAssertEqual(negPk1[1..<33], pk1[1..<33])
        XCTAssertNotEqual(negPk1[0], pk1[0])
        XCTAssertThrowsError(try BitSecp256k1.publicKeyCombine([pk1, negPk1]))

        // Scalar arithmetic: 3 + 5 == 8, 3 * 5 == 15
        XCTAssertEqual(try BitSecp256k1.privateKeyTweakAdd(sk1, tweak: sk2), skSum)
        XCTAssertEqual(try BitSecp256k1.privateKeyTweakMul(sk1, tweak: sk2), skProd)
        XCTAssertThrowsError(try BitSecp256k1.publicKeyCombine([]))
    }

    func test_schnorrPrivateKeyConstantTimeEqualityAndValueSemantics() throws {
        let baseScalar = hexData("B7E151628AED2A6ABF7158809CF4F3C762E7160F38B4DA56A784D9045190CFEF")
        let keyA = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: baseScalar)
        let keyB = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: baseScalar)

        XCTAssertEqual(keyA, keyB)
        XCTAssertEqual(keyA.dataRepresentation, baseScalar)
        XCTAssertEqual(keyA.xonlyPublicKey, keyB.xonlyPublicKey)

        // Mutating any single bit (first byte, middle byte, last byte) must report inequality.
        for bitOffset in [0, 15, 31] {
            var mutated = [UInt8](baseScalar)
            mutated[bitOffset] ^= 0x01
            let other = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: Data(mutated))
            XCTAssertNotEqual(keyA, other)
            XCTAssertNotEqual(other, keyA)
        }

        // Value-semantic copies keep independent lifetime and produce identical signatures
        // even after a peer copy is released.
        let message = [UInt8](hexData("243F6A8885A308D313198A2E03707344A4093822299F31D0082EFA98EC4E6C89"))
        let aux = [UInt8](hexData("0000000000000000000000000000000000000000000000000000000000000001"))
        let expectedSig = try keyA.sign(message: message, auxiliaryRand: aux)

        let survivor: BitSecp256k1.SchnorrPrivateKey = try {
            let scoped = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: baseScalar)
            let copy = scoped
            XCTAssertEqual(copy, scoped)
            return copy
        }()

        XCTAssertEqual(survivor, keyA)
        XCTAssertEqual(survivor.dataRepresentation, baseScalar)
        let survivorSig = try survivor.sign(message: message, auxiliaryRand: aux)
        XCTAssertEqual(survivorSig, expectedSig)
        XCTAssertTrue(BitSecp256k1.verifySchnorr(
            signature: survivorSig,
            message: message,
            xonlyPublicKey: survivor.xonlyPublicKey
        ))
    }
}
