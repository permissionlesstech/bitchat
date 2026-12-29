//
// CashuAttestation.swift
// bitchat
//
// Hardware attestation is evidence of app/device integrity, not proof of coin deletion.
// Evidence formats and digests follow NUT-XX; the acceptance policy matches Android.
// See docs/cashu-attestation.md for platform differences and offline limits.

import BitFoundation
import CryptoKit
import Foundation
import Security
#if os(iOS)
import DeviceCheck
#endif

/// NUT-XX evidence: the `att` member of a payment payload.
struct CashuEvidence: Codable, Equatable {
    static let android = "android-rkp"
    static let apple = "apple-appattest"

    /// Format identifier.
    var f: String
    /// DER certificates, leaf first. Android includes its root; Apple stops at the intermediate.
    var certs: [Data]
    /// App Attest authenticator data of the key's attestation (Apple only).
    var authData: Data?
    /// App Attest authenticator data of this payment's assertion, and its signature (Apple only).
    var sigAuthData: Data?
    var sig: Data?
}

enum CashuAttestationError: LocalizedError {
    case malformed, untrustedChain, wrongChallenge, unknownApp, untrustedDevice, badSignature, unsupported, staleSecurityData

    var errorDescription: String? {
        switch self {
        case .malformed: "malformed attestation"
        case .untrustedChain: "attestation is not certified by Apple or by Google's remote provisioning"
        case .wrongChallenge: "attestation belongs to a different payment request"
        case .unknownApp: "sender is not running a recognized bitchat build"
        case .untrustedDevice: "sender's device is not in a trusted state"
        case .badSignature: "payment is not signed by the attested device"
        case .staleSecurityData: "security data expired — open wallet online"
        case .unsupported: "this device can't attest payments"
        }
    }
}

// MARK: - Verification

enum CashuAttestationVerifier {
    struct Policy {
        var iosAppIDs: Set<String> = ["L3N5LHJD5Y.chat.bitchat"]
        var androidSignerDigests: Set<String> = ["3b03fa66a5451321100792f5b55a7b4966d5c8dc10c6daa40aa95ea489531bca"]
        /// SHA-256 of the root's public key info. Only Google's remote-provisioning root (Key Attestation CA1):
        /// the legacy RSA root also signs factory keyboxes, which leak.
        var androidRoots: Set<String> = ["3ee44512a1af2beb39c889490c60ea3f82e43f5d5a5532f5ab9419f676cd07ec"]
        /// Apple App Attestation Root CA, DER. The payer does not send it; the receiver appends its own copy.
        var appleRoot = CashuAttestationVerifier.pinnedAppleRoot
        var grapheneKeys = CashuTrust.grapheneKeys
        var minAndroidVersion: Int64 = 43
        var minAppleVersion: Int64 = 2
        /// Test devices only: accepts development App Attest keys, any app signer and any build number. Never set in release builds.
        var development = false

        init() {
            #if DEBUG
            development = UserDefaults.standard.bool(forKey: "cashu.debugDevelopmentPolicy")
            #endif
        }
    }

    static let pinnedAppleRoot = Data(base64Encoded: "MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYwJAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwKQXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNaFw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlvbiBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9ybmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdhNbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9auYen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijVoyFraWVIyd/dganmrduC1bmTBGwD")!

    private static let oidAppleNonce = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x08, 0x02])
    private static let oidAndroidKeyDescription = Data([0x2B, 0x06, 0x01, 0x04, 0x01, 0xD6, 0x79, 0x02, 0x01, 0x11])
    /// Present on the attestation-key certificate of remotely provisioned (RKP) chains only.
    private static let oidAndroidProvisioningInfo = Data([0x2B, 0x06, 0x01, 0x04, 0x01, 0xD6, 0x79, 0x02, 0x01, 0x1E])

    /// NUT-XX `A`: the client data hash an App Attest key is attested with.
    static let enrollmentChallenge = Data(SHA256.hash(data: Data("cashu-att-enroll-v1".utf8)))

    /// NUT-XX `D`: commits to the receiver's request key `k` (33-byte compressed point) and to the proofs paid, in payload order.
    static func paymentDigest(k: Data, secrets: [String]) throws -> Data {
        guard k.count == 33, !secrets.isEmpty else { throw CashuAttestationError.malformed }
        return Data(SHA256.hash(data: Data("cashu-att-pay-v1".utf8) + k + secrets.reduce(Data()) { $0 + Data(SHA256.hash(data: Data($1.utf8))) }))
    }

    /// Throws unless `evidence` is valid for this request key and exactly these proofs. Keeps no state.
    static func verify(_ evidence: CashuEvidence, k: Data, secrets: [String],
                       revocations: CashuRevocations? = CashuRevocations.load(), now: Date = Date(), policy: Policy = Policy()) throws {
        let digest = try paymentDigest(k: k, secrets: secrets)
        switch evidence.f {
        case CashuEvidence.apple:
            let key = try verifyApple(evidence, now: now, policy: policy).key
            guard let authData = evidence.sigAuthData, let signature = evidence.sig else { throw CashuAttestationError.malformed }
            let assertion = try CashuAppleAuth(authData, enrollment: false)
            // The counter is not tracked across payments: a replayed assertion signs a digest whose `k` is used up.
            guard assertion.counter > 0, assertion.rpID == evidence.authData?.prefix(32) else { throw CashuAttestationError.unknownApp }
            if !policy.development { try assertion.checkRelease(minVersion: policy.minAppleVersion) }
            let signed = Data(SHA256.hash(data: authData + digest))
            guard SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256, signed as CFData, signature as CFData, nil) else { throw CashuAttestationError.badSignature }
        case CashuEvidence.android:
            try verifyAndroid(evidence, digest: digest, revocations: revocations, now: now, policy: policy)
        default: throw CashuAttestationError.malformed
        }
    }

    private static func isKnownApp(rpIdHash: Data, policy: Policy) -> Bool {
        policy.iosAppIDs.contains { Data(SHA256.hash(data: Data($0.utf8))) == rpIdHash }
    }

    /// `androidRoots` nil: an Apple chain, whose last certificate is this device's own pinned root.
    private static func verifyChain(_ ders: [Data], androidRoots: Set<String>?, now: Date) throws -> [Certificate] {
        let apple = androidRoots == nil
        guard (2...8).contains(ders.count), ders.allSatisfy({ $0.count <= 16_384 }) else { throw CashuAttestationError.malformed }
        let chain = ders.compactMap(Certificate.init)
        guard chain.count == ders.count, Set(ders).count == ders.count,
              androidRoots?.contains(Data(SHA256.hash(data: chain.last!.spki)).hexEncodedString()) ?? true,
              let point = SecKeyCopyExternalRepresentation(chain[0].key, nil) as Data?, point.count == 65, point.first == 4 else { throw CashuAttestationError.untrustedChain }
        var validationTime = now
        if apple {
            let issued = chain[0].notBefore
            guard issued <= now.addingTimeInterval(300), now.timeIntervalSince(issued) <= CashuTrust.maxOffline,
                  chain.dropFirst().allSatisfy({ $0.notBefore <= now && $0.notAfter > now }) else { throw CashuAttestationError.staleSecurityData }
            validationTime = max(issued, min(now, chain[0].notAfter.addingTimeInterval(-1)))
        }
        guard chain.last!.notBefore <= now, chain.last!.notAfter > now else { throw CashuAttestationError.untrustedChain }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(chain.map(\.certificate) as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else { throw CashuAttestationError.untrustedChain }
        SecTrustSetAnchorCertificates(trust, [chain.last!.certificate] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, validationTime as CFDate)
        guard SecTrustEvaluateWithError(trust, nil), let evaluated = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              evaluated.map({ SecCertificateCopyData($0) as Data }) == ders else { throw CashuAttestationError.untrustedChain }
        return chain
    }

    fileprivate static func verifyApple(_ att: CashuEvidence, now: Date, policy: Policy) throws -> Certificate {
        let chain = try verifyChain(att.certs + [policy.appleRoot], androidRoots: nil, now: now)
        let leaf = chain[0]
        guard !chain.dropFirst().contains(where: { $0.extensions[oidAppleNonce] != nil }),
              let authData = att.authData, let publicKey = SecKeyCopyExternalRepresentation(leaf.key, nil) as Data? else { throw CashuAttestationError.malformed }
        let auth = try CashuAppleAuth(authData, enrollment: true, development: policy.development)
        let nonce = Data(SHA256.hash(data: authData + enrollmentChallenge))
        guard let ext = leaf.extensions[oidAppleNonce], let sequence = DERNode.single(ext, tag: 16),
              sequence.children.count == 1, let tagged = sequence.children.first, tagged.tagClass == 2, tagged.tag == 1,
              let octets = DERNode.single(tagged.content, tag: 4), octets.content == nonce else { throw CashuAttestationError.wrongChallenge }
        guard policy.development || isKnownApp(rpIdHash: auth.rpID, policy: policy), auth.credential == Data(SHA256.hash(data: publicKey)) else { throw CashuAttestationError.unknownApp }
        if !policy.development { try auth.checkRelease(minVersion: policy.minAppleVersion) }
        return leaf
    }

    /// The certificate of a key generated for this payment is the evidence: its attestation challenge is the digest.
    fileprivate static func verifyAndroid(_ att: CashuEvidence, digest: Data, revocations: CashuRevocations?, now: Date, policy: Policy) throws {
        let chain = try verifyChain(att.certs, androidRoots: policy.androidRoots, now: now)
        // Only the hardware-issued key description counts, and only remotely provisioned attestation keys issue it.
        guard chain.lastIndex(where: { $0.extensions[oidAndroidKeyDescription] != nil }) == 0,
              chain[1].extensions[oidAndroidProvisioningInfo] != nil else { throw CashuAttestationError.untrustedChain }
        guard let revocations else { throw CashuAttestationError.staleSecurityData }
        try revocations.check(serialNumbers: chain.map(\.serial), now: now)
        let leaf = chain[0]
        guard let ext = leaf.extensions[oidAndroidKeyDescription], let sequence = DERNode.single(ext, tag: 16) else { throw CashuAttestationError.malformed }
        let description = sequence.children
        guard description.count == 8, description[4].tag == 4, description[4].content == digest else { throw CashuAttestationError.wrongChallenge }
        guard let attLevel = description[1].integer, let keyLevel = description[3].integer,
              [1, 2].contains(attLevel), [1, 2].contains(keyLevel) else { throw CashuAttestationError.untrustedDevice }
        func authorization(_ list: DERNode, _ tag: Int) throws -> DERNode {
            let matches = list.children.filter { $0.tagClass == 2 && $0.tag == tag }
            guard matches.count == 1, matches[0].children.count == 1 else { throw CashuAttestationError.malformed }
            return matches[0].children[0]
        }
        let app = try authorization(description[6], 709)
        guard app.tag == 4, let appID = DERNode.single(app.content, tag: 16), appID.children.count == 2 else { throw CashuAttestationError.unknownApp }
        let packages = appID.children[0].children
        let signers = appID.children[1].children
        guard packages.count == 1, packages[0].children.count == 2,
              packages[0].children[0].content == Data("com.bitchat.droid".utf8),
              let version = packages[0].children[1].integer, policy.development || version >= policy.minAndroidVersion,
              !signers.isEmpty, signers.allSatisfy({ $0.tag == 4 && (policy.development || policy.androidSignerDigests.contains($0.content.hexEncodedString())) }) else { throw CashuAttestationError.unknownApp }
        let hardware = description[7]
        guard try authorization(hardware, 702).integer == 0 else { throw CashuAttestationError.untrustedDevice }
        let root = try authorization(hardware, 704).children
        guard root.count == 4, root[1].tag == 1, root[1].content == Data([0xff]),
              let boot = root[2].integer,
              boot == 0 || (boot == 1 && policy.grapheneKeys.contains(root[0].content.hexEncodedString())) else { throw CashuAttestationError.untrustedDevice }
        guard let osVersion = try authorization(hardware, 705).integer, osVersion >= 130000 else { throw CashuAttestationError.untrustedDevice }
        for tag in [706, 718, 719] {
            guard let value = try authorization(hardware, tag).integer else { throw CashuAttestationError.untrustedDevice }
            try CashuTrust.checkPatch(value, includesDay: tag != 706, now: now)
        }
    }
}

// MARK: - Minimal DER / X.509

struct DERNode {
    let tagClass: UInt8
    let tag: Int
    let content: Data
    /// The whole element including tag and length.
    let raw: Data

    var children: [DERNode] { Self.parse(content) }

    static func single(_ data: Data, tag: Int) -> DERNode? {
        let nodes = parse(data)
        guard nodes.count == 1, nodes[0].tagClass == 0, nodes[0].tag == tag else { return nil }
        return nodes[0]
    }

    var integer: Int64? {
        guard tagClass == 0, tag == 2 || tag == 10, !content.isEmpty, content.count <= 8, content.first! < 128 else { return nil }
        return content.reduce(0) { $0 << 8 | Int64($1) }
    }

    /// Parses consecutive elements; returns [] on any malformed input.
    static func parse(_ data: Data) -> [DERNode] {
        let bytes = [UInt8](data)
        var index = 0
        var nodes: [DERNode] = []
        while index < bytes.count {
            let start = index
            let first = bytes[index]
            index += 1
            var tag = Int(first & 0x1F)
            if tag == 0x1F {
                tag = 0
                while true {
                    guard index < bytes.count, tag < 1 << 20 else { return [] }
                    let byte = bytes[index]
                    index += 1
                    tag = tag << 7 | Int(byte & 0x7F)
                    if byte & 0x80 == 0 { break }
                }
            }
            guard index < bytes.count else { return [] }
            var length = Int(bytes[index])
            index += 1
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count >= 1, count <= 3, index + count <= bytes.count else { return [] }
                length = 0
                for _ in 0..<count {
                    length = length << 8 | Int(bytes[index])
                    index += 1
                }
            }
            guard index + length <= bytes.count else { return [] }
            nodes.append(DERNode(tagClass: first >> 6, tag: tag, content: Data(bytes[index..<index + length]), raw: Data(bytes[start..<index + length])))
            index += length
        }
        return nodes
    }
}

private struct Certificate {
    let certificate: SecCertificate
    let key: SecKey
    let serial: String
    let spki: Data
    let notBefore: Date
    let notAfter: Date
    let extensions: [Data: Data]

    init?(_ der: Data) {
        guard let sequence = DERNode.single(der, tag: 16), sequence.children.count == 3,
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate) else { return nil }
        let tbs = sequence.children[0].children
        let offset = tbs.first?.tagClass == 2 ? 1 : 0
        guard tbs.count >= offset + 6, tbs[offset].tag == 2, !tbs[offset].content.isEmpty,
              let before = Self.date(tbs[offset + 3].children.first), let after = Self.date(tbs[offset + 3].children.last) else { return nil }
        self.certificate = certificate
        self.key = key
        self.notBefore = before
        self.notAfter = after
        spki = tbs[offset + 5].raw
        let hex = tbs[offset].content.hexEncodedString().drop(while: { $0 == "0" })
        serial = hex.isEmpty ? "0" : String(hex)
        var extensions: [Data: Data] = [:]
        let containers = tbs.filter { $0.tagClass == 2 && $0.tag == 3 }
        guard containers.count <= 1 else { return nil }
        for entry in containers.first?.children.first?.children ?? [] {
            let fields = entry.children
            guard (2...3).contains(fields.count), fields[0].tag == 6, fields.last!.tag == 4,
                  extensions[fields[0].content] == nil else { return nil }
            extensions[fields[0].content] = fields.last!.content
        }
        self.extensions = extensions
    }

    private static func date(_ node: DERNode?) -> Date? {
        guard let node, node.tag == 23 || node.tag == 24, let text = String(data: node.content, encoding: .ascii) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        formatter.dateFormat = node.tag == 23 ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        // RFC 5280 UTCTime maps 50…99 to 1950…1999, 00…49 to 2000…2049.
        formatter.twoDigitStartDate = Date(timeIntervalSince1970: -631152000)
        return formatter.date(from: text)
    }
}

// MARK: - This device (App Attest)

enum CashuDeviceAttestor {
    private struct Stored: Codable {
        var keyID: String
        /// Attestation of the key: certs and authData; `sig` is filled per payment.
        var evidence: CashuEvidence
    }

    private static let keychainService = "chat.bitchat.cashu"
    private static let keychainKey = "cashu.attestation.v3"

    static var isSupported: Bool {
        #if os(iOS)
        DCAppAttestService.shared.isSupported
        #else
        false
        #endif
    }

    /// True once a key has been attested recently enough, i.e. signing works offline.
    static func isReady(keychain: KeychainManagerProtocol) -> Bool {
        stored(keychain: keychain) != nil
    }

    private static func stored(keychain: KeychainManagerProtocol) -> Stored? {
        guard let data = keychain.load(key: keychainKey, service: keychainService),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              let leaf = stored.evidence.certs.first.flatMap(Certificate.init),
              Date().timeIntervalSince(leaf.notBefore) < CashuTrust.maxOffline - 3600 else { return nil }
        return stored
    }

    #if os(iOS)
    /// Enrolls or renews with Apple; a recent enrolled key can sign payments offline.
    static func prepare(keychain: KeychainManagerProtocol) async throws {
        if stored(keychain: keychain) != nil { return }
        guard isSupported else { throw CashuAttestationError.unsupported }
        let service = DCAppAttestService.shared
        let keyID = try await service.generateKey()
        let object = try await service.attestKey(keyID, clientDataHash: CashuAttestationVerifier.enrollmentChallenge)
        guard case .map(let map)? = CBOR.decode(object), case .text("apple-appattest")? = map["fmt"], case .bytes(let authData)? = map["authData"],
              case .map(let statement)? = map["attStmt"], case .array(let x5c)? = statement["x5c"] else {
            throw CashuAttestationError.malformed
        }
        let certs = x5c.compactMap { item -> Data? in
            if case .bytes(let der) = item { return der }
            return nil
        }
        let evidence = CashuEvidence(f: CashuEvidence.apple, certs: certs, authData: authData)
        // A key this build's own policy would reject must not look ready.
        _ = try CashuAttestationVerifier.verifyApple(evidence, now: Date(), policy: .init())
        keychain.save(key: keychainKey, data: try JSONEncoder().encode(Stored(keyID: keyID, evidence: evidence)), service: keychainService, accessible: nil)
    }

    /// Evidence for a payment digest, signed by the attested key. Works offline.
    static func evidence(digest: Data, keychain: KeychainManagerProtocol) async throws -> CashuEvidence {
        guard var evidence = stored(keychain: keychain).map(\.evidence),
              let keyID = stored(keychain: keychain)?.keyID else { throw CashuAttestationError.unsupported }
        let assertion = try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: digest)
        guard case .map(let map)? = CBOR.decode(assertion), case .bytes(let signature)? = map["signature"],
              case .bytes(let authData)? = map["authenticatorData"] else { throw CashuAttestationError.malformed }
        evidence.sig = signature
        evidence.sigAuthData = authData
        return evidence
    }
    #endif
}

/// Just enough definite-length CBOR to unpack App Attest objects.
indirect enum CBOR {
    enum Key: Hashable, ExpressibleByStringLiteral {
        case text(String), number(Int64)
        init(stringLiteral value: String) { self = .text(value) }
    }
    case unsigned(UInt64), negative(Int64), bytes(Data), text(String), array([CBOR]), map([Key: CBOR])

    #if os(iOS)
    static func decode(_ data: Data) -> CBOR? {
        var index = 0
        guard let result = read([UInt8](data), &index, depth: 0), index == data.count else { return nil }
        return result
    }
    #endif

    static func read(_ bytes: [UInt8], _ index: inout Int, depth: Int) -> CBOR? {
        guard depth < 8, index < bytes.count else { return nil }
        let head = bytes[index]
        index += 1
        var argument = UInt64(head & 0x1F)
        if argument >= 24 {
            guard argument <= 27 else { return nil }
            let width = 1 << Int(argument - 24)
            guard index + width <= bytes.count else { return nil }
            argument = bytes[index..<index + width].reduce(0) { $0 << 8 | UInt64($1) }
            index += width
        }
        switch head >> 5 {
        case 0:
            return .unsigned(argument)
        case 1:
            guard argument <= UInt64(Int64.max) else { return nil }
            return .negative(-1 - Int64(argument))
        case 2, 3:
            guard argument <= UInt64(bytes.count - index) else { return nil }
            let slice = bytes[index..<index + Int(argument)]
            index += Int(argument)
            return head >> 5 == 2 ? .bytes(Data(slice)) : String(bytes: slice, encoding: .utf8).map(CBOR.text)
        case 4:
            guard argument <= 64 else { return nil }
            var items: [CBOR] = []
            for _ in 0..<argument {
                guard let item = read(bytes, &index, depth: depth + 1) else { return nil }
                items.append(item)
            }
            return .array(items)
        case 5:
            guard argument <= 64 else { return nil }
            var map: [Key: CBOR] = [:]
            for _ in 0..<argument {
                guard let raw = read(bytes, &index, depth: depth + 1) else { return nil }
                let key: Key
                switch raw {
                case .text(let text): key = .text(text)
                case .unsigned(let n) where n <= UInt64(Int64.max): key = .number(Int64(n))
                case .negative(let n): key = .number(n)
                default: return nil
                }
                guard map[key] == nil, let value = read(bytes, &index, depth: depth + 1) else { return nil }
                map[key] = value
            }
            return .map(map)
        default:
            return nil
        }
    }
}
