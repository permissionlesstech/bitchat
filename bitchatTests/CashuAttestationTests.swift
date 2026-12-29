import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct CashuAttestationTests {
    private struct Fixture: Decodable {
        struct Case: Decodable { let name: String; let valid: Bool; let development: Bool; let att: CashuEvidence }
        struct Envelope: Decodable { let e: String; let nonce: String; let plaintext: String; let E: String; let c: String }
        let now: Double
        let root: Data
        let rootHash: String
        let rootSpki: String
        let androidSigner: String
        let iosAppID: String
        let grapheneKey: String
        let k: String
        let kSecret: String
        let secrets: [String]
        let D: String
        let A: String
        let envelope: Envelope
        let cases: [Case]
        var date: Date { Date(timeIntervalSince1970: now / 1000) }
        var key: Data { Data(hexString: k)! }
        var fresh: CashuRevocations { CashuRevocations(fetchedAt: date, serials: []) }
        func policy(development: Bool = false) -> CashuAttestationVerifier.Policy {
            var p = CashuAttestationVerifier.Policy()
            p.androidRoots = [rootSpki]; p.appleRoot = root
            p.iosAppIDs = [iosAppID]; p.androidSignerDigests = [androidSigner]
            p.grapheneKeys = [grapheneKey]
            p.development = development
            return p
        }
    }
    private final class BundleAnchor: NSObject {}
    private func fixture() throws -> Fixture {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleAnchor.self)
        #endif
        let url = try #require(bundle.url(forResource: "cashu-attestation-v3", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    @Test func sharedAndroidAndAppleVectors() throws {
        let f = try fixture()
        for test in f.cases {
            do {
                try CashuAttestationVerifier.verify(test.att, k: f.key, secrets: f.secrets,
                    revocations: f.fresh, now: f.date, policy: f.policy(development: test.development))
                #expect(test.valid, "unexpected acceptance: \(test.name)")
            } catch { #expect(!test.valid, "\(test.name): \(error)") }
        }
        // The relaxed policy exists for test devices only and is off unless a debug hook turns it on.
        #expect(!CashuAttestationVerifier.Policy().development)
        // It takes a build below the first release with this code: a branch build has the number of the release before.
        let older = try #require(f.cases.first { $0.name == "outdated_app" })
        try CashuAttestationVerifier.verify(older.att, k: f.key, secrets: f.secrets, revocations: f.fresh, now: f.date, policy: f.policy(development: true))
        #expect(CashuAttestationVerifier.Policy().androidRoots == ["3ee44512a1af2beb39c889490c60ea3f82e43f5d5a5532f5ab9419f676cd07ec"])
        // The built-in Apple root is the real one.
        #expect(Data(SHA256.hash(data: CashuAttestationVerifier.Policy().appleRoot)).hexEncodedString() == "1cb9823ba28ba6ad2d33a006941de2ae4f513ef1d4e831b9f7e0fa7b6242c932")
    }

    @Test func digestsMatchTheNUTVectorsAndBindKeyAndProofs() throws {
        let f = try fixture(), stock = f.cases[0].att
        // Android evidence is the certificate chain alone.
        #expect(stock.f == CashuEvidence.android && stock.sig == nil)
        #expect(try CashuAttestationVerifier.paymentDigest(k: f.key, secrets: f.secrets).hexEncodedString() == f.D)
        #expect(CashuAttestationVerifier.enrollmentChallenge.hexEncodedString() == f.A)
        // Evidence covers exactly these proofs, in this order, for this request key.
        let otherKey = try CashuEnvelope.publicKey(Data(repeating: 7, count: 32))
        for (k, secrets) in [(f.key, Array(f.secrets.reversed())), (f.key, [f.secrets[0]]), (otherKey, f.secrets)] {
            #expect(throws: (any Error).self) {
                try CashuAttestationVerifier.verify(stock, k: k, secrets: secrets, revocations: f.fresh, now: f.date, policy: f.policy())
            }
        }
        var unknown = stock; unknown.f = "android-key"
        #expect(throws: (any Error).self) {
            try CashuAttestationVerifier.verify(unknown, k: f.key, secrets: f.secrets, revocations: f.fresh, now: f.date, policy: f.policy())
        }
    }

    @Test func missingStaleFutureAndRevokedSecurityDataFailClosed() throws {
        let f = try fixture(), stock = f.cases[0].att
        for snapshot: CashuRevocations? in [nil, .init(fetchedAt: f.date.addingTimeInterval(-CashuTrust.maxOffline - 1), serials: []), .init(fetchedAt: f.date.addingTimeInterval(301), serials: [])] {
            #expect(throws: (any Error).self) {
                try CashuAttestationVerifier.verify(stock, k: f.key, secrets: f.secrets, revocations: snapshot, now: f.date, policy: f.policy())
            }
        }
        #expect(throws: (any Error).self) { try CashuRevocations(fetchedAt: f.date, serials: ["123"]).check(serialNumbers: ["123"], now: f.date) }
        #expect(throws: (any Error).self) { try CashuRevocations.parse(Data("{}".utf8), fetchedAt: f.date) }
    }

    @Test func envelopeMatchesTheSharedVectorAndCarriesAVerifiablePayment() throws {
        let f = try fixture(), e = try #require(Data(hexString: f.envelope.e)), nonce = try #require(Data(hexString: f.envelope.nonce))
        let secret = try #require(Data(hexString: f.kSecret)), E = try #require(Data(hexString: f.envelope.E))
        // NIP-44's own example: secrets 1 and 2 share this conversation key.
        #expect(try CashuEnvelope.conversationKey(secret: secret, publicKey: E).hexEncodedString() == "c41c775356fd92eadc63ff5a0dc1da211b268cbea22316767095b2871ea1412d")
        let sealed = try CashuEnvelope.seal(Data(f.envelope.plaintext.utf8), to: f.key, ephemeral: e, nonce: nonce)
        #expect(sealed.E == f.envelope.E && sealed.c == f.envelope.c)
        let opened = try CashuEnvelope.open(f.envelope.c, from: E, secret: secret)
        #expect(opened == Data(f.envelope.plaintext.utf8))
        // What comes out is a NUT-18 payload whose evidence verifies against its own proofs.
        let payload = try JSONDecoder().decode(CashuPayload.self, from: opened)
        #expect(payload.proofs.map(\.secret) == f.secrets && payload.mint == "https://mint.example")
        try CashuAttestationVerifier.verify(try #require(payload.att), k: f.key, secrets: payload.proofs.map(\.secret), revocations: f.fresh, now: f.date, policy: f.policy())
        // Evidence in a format this build cannot read is dropped, not fatal: the ecash is still taken.
        var later = try #require(JSONSerialization.jsonObject(with: opened) as? [String: Any])
        later["att"] = ["f": "later-format", "proof": "x"]
        #expect(try JSONDecoder().decode(CashuPayload.self, from: JSONSerialization.data(withJSONObject: later)).att == nil)
        // A flipped bit, another key and a truncated payload are all refused.
        var raw = try #require(Data(base64Encoded: f.envelope.c)); raw[40] ^= 1
        #expect(throws: (any Error).self) { try CashuEnvelope.open(raw.base64EncodedString(), from: E, secret: secret) }
        #expect(throws: (any Error).self) { try CashuEnvelope.open(f.envelope.c, from: E, secret: e) }
        #expect(throws: (any Error).self) { try CashuEnvelope.open(String(f.envelope.c.prefix(40)), from: E, secret: secret) }
        let random = try CashuEnvelope.seal(Data("x".utf8), to: f.key)
        #expect(try CashuEnvelope.open(random.c, from: #require(Data(hexString: random.E)), secret: secret) == Data("x".utf8))
    }
}
