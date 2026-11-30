//
// PushGatewayTests.swift
// PushGatewayTests
//

import BitSecp256k1
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PushGatewayCore

struct PushGatewayTests {

    private func makeSignedNIP98Header(
        key: BitSecp256k1.SchnorrPrivateKey,
        url: String,
        method: String,
        body: Data? = nil,
        createdAt: Int = Int(Date().timeIntervalSince1970)
    ) throws -> String {
        let pubkeyHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        var tags: [[String]] = [["u", url], ["method", method]]
        if let body, !body.isEmpty {
            let hashHex = Data(SHA256.hash(data: body)).map { String(format: "%02x", $0) }.joined()
            tags.append(["payload", hashHex])
        }
        let serialized: [Any] = [0, pubkeyHex, createdAt, 27235, tags, ""]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let id = digest.map { String(format: "%02x", $0) }.joined()
        let sig = try key.sign(message: Array(digest), auxiliaryRand: [UInt8](repeating: 7, count: 32))
        let sigHex = sig.map { String(format: "%02x", $0) }.joined()

        let event: [String: Any] = [
            "id": id,
            "pubkey": pubkeyHex,
            "created_at": createdAt,
            "kind": 27235,
            "tags": tags,
            "content": "",
            "sig": sigHex
        ]
        let eventData = try JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes])
        return "Nostr " + eventData.base64EncodedString()
    }

    @Test func apnsKeyIDInferenceAndES256JWTSigning() throws {
        #expect(APNSConfiguration.inferKeyID(fromPath: "/Users/jack/Downloads/AuthKey_ABC1234567.p8") == "ABC1234567")
        #expect(APNSConfiguration.inferKeyID(fromPath: "/tmp/random.p8") == nil)

        // Generate ephemeral P256 key (same curve as Apple's .p8 APNs keys)
        let privateKey = P256.Signing.PrivateKey()
        let config = APNSConfiguration(
            keyID: "ABC1234567",
            teamID: "L3N5LHJD5Y",
            defaultBundleID: "chat.bitchat",
            privateKeyPEM: privateKey.pemRepresentation
        )
        let client = try APNSClient(config: config)
        let jwt = try client.providerJWT()
        let segments = jwt.split(separator: ".")
        #expect(segments.count == 3)

        // Verify the ES256 signature with the corresponding P256 public key
        let signingInput = Data("\(segments[0]).\(segments[1])".utf8)
        var sigB64 = String(segments[2]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while sigB64.count % 4 != 0 { sigB64.append("=") }
        let sigRaw = try #require(Data(base64Encoded: sigB64))
        let ecdsaSig = try P256.Signing.ECDSASignature(rawRepresentation: sigRaw)
        #expect(privateKey.publicKey.isValidSignature(ecdsaSig, for: signingInput))
    }

    @Test func nip98SchnorrAuthVerifiesAndRejectsTampering() throws {
        let key = try BitSecp256k1.SchnorrPrivateKey()
        let expectedPubkey = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let header = try makeSignedNIP98Header(
            key: key,
            url: "https://push.bitchat.free/v1/register",
            method: "POST"
        )

        let authed = try NIP98Verifier.verify(
            authorizationHeader: header,
            expectedMethod: "POST",
            expectedPath: "/v1/register",
            allowedOrigins: ["https://push.bitchat.free"]
        )
        #expect(authed == expectedPubkey)

        // Wrong origin rejected (prevents cross-gateway replay attacks)
        #expect(throws: NIP98Error.urlMismatch) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: header,
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: ["https://bitchat-push.fly.dev"]
            )
        }

        // Wrong path rejected
        #expect(throws: NIP98Error.urlMismatch) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: header,
                expectedMethod: "POST",
                expectedPath: "/v1/unregister",
                allowedOrigins: ["https://push.bitchat.free"]
            )
        }

        // Payload hash mismatch rejected (prevents body substitution)
        let originalBody = Data(#"{"token":"legit","pubkey":"abc"}"#.utf8)
        let tamperedBody = Data(#"{"token":"attacker","pubkey":"abc"}"#.utf8)
        let boundHeader = try makeSignedNIP98Header(
            key: key,
            url: "https://push.bitchat.free/v1/register",
            method: "POST",
            body: originalBody
        )
        #expect(throws: NIP98Error.payloadMismatch) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: boundHeader,
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: ["https://push.bitchat.free"],
                requestBody: tamperedBody,
                requirePayloadHash: true
            )
        }

        // Expired timestamp rejected
        let oldHeader = try makeSignedNIP98Header(
            key: key,
            url: "https://push.bitchat.free/v1/register",
            method: "POST",
            createdAt: Int(Date().timeIntervalSince1970) - 600
        )
        #expect(throws: NIP98Error.expiredTimestamp) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: oldHeader,
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: ["https://push.bitchat.free"]
            )
        }

        // Extreme Int.min / Int.max timestamps reject cleanly without integer overflow trap
        for extreme in [Int.min, Int.max] {
            let extremeEvent: [String: Any] = [
                "id": String(repeating: "0", count: 64),
                "pubkey": expectedPubkey,
                "created_at": extreme,
                "kind": 27235,
                "tags": [["u", "https://push.bitchat.free/v1/register"], ["method", "POST"]],
                "content": "",
                "sig": String(repeating: "0", count: 128)
            ]
            let raw = try JSONSerialization.data(withJSONObject: extremeEvent)
            let extremeHeader = "Nostr " + raw.base64EncodedString()
            #expect(throws: NIP98Error.expiredTimestamp) {
                _ = try NIP98Verifier.verify(
                    authorizationHeader: extremeHeader,
                    expectedMethod: "POST",
                    expectedPath: "/v1/register"
                )
            }
        }
    }

    @Test func routerRegisterTestPushAndRelayDispatch() async throws {
        let p256 = P256.Signing.PrivateKey()
        let deliveredURLs = LockedList<URL>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if let url = req.url { deliveredURLs.append(url) }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        let store = RegistrationStore()
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: ["https://push.bitchat.free"]
        )
        let userKey = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = userKey.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()

        let regBody = try JSONSerialization.data(withJSONObject: [
            "platform": "ios",
            "token": "deadbeef01020304",
            "pubkey": pubkeyHex,
            "bundle_id": "chat.bitchat",
            "sandbox": true,
            "silent_only": false
        ])
        let authHeader = try makeSignedNIP98Header(
            key: userKey,
            url: "https://push.bitchat.free/v1/register",
            method: "POST",
            body: regBody
        )

        // Replaying an auth header signed for another gateway MUST fail with 401
        let foreignHeader = try makeSignedNIP98Header(
            key: userKey,
            url: "https://evil-gateway.example/v1/register",
            method: "POST",
            body: regBody
        )
        let foreignResp = await router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/register",
            headers: ["authorization": foreignHeader],
            body: regBody
        ))
        #expect(foreignResp.statusCode == 401)
        #expect(store.pubkeyCount == 0)

        let regResp = await router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/register",
            headers: ["authorization": authHeader],
            body: regBody
        ))
        #expect(regResp.statusCode == 200)
        #expect(store.pubkeyCount == 1)

        // Test push hits sandbox APNs endpoint
        let testAuth = try makeSignedNIP98Header(
            key: userKey,
            url: "https://push.bitchat.free/v1/test-push",
            method: "POST"
        )
        let testResp = await router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/test-push",
            headers: ["authorization": testAuth],
            body: Data()
        ))
        #expect(testResp.statusCode == 200)
        #expect(deliveredURLs.snapshot.first?.host == "api.sandbox.push.apple.com")

        // Simulated kind-1059 relay arrival triggers APNs wakeup once (deduped across relays)
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)
        let frame = "[\"EVENT\",\"sub\",{\"id\":\"evt-123\",\"kind\":1059,\"tags\":[[\"p\",\"\(pubkeyHex)\"]]}]"
        watcher.handleRelayMessage(frame)
        watcher.handleRelayMessage(frame) // duplicate from 2nd relay
        try await Task.sleep(for: .milliseconds(80))
        #expect(deliveredURLs.snapshot.count == 2) // 1 from test-push + 1 from deduplicated relay event
    }

    @Test func registrationsExpireAfterInactivityTTLAndRefreshExtendsLifetime() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedValue(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-ttl-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(
            persistenceURL: persistURL,
            registrationTTL: RegistrationStore.defaultRegistrationTTL,
            now: { clock.value }
        )

        let pubkeyA = String(repeating: "a", count: 64)
        let pubkeyB = String(repeating: "b", count: 64)
        store.register(
            pubkeyHex: pubkeyA,
            device: DeviceRegistration(
                token: "aaaa1111",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        store.register(
            pubkeyHex: pubkeyB,
            device: DeviceRegistration(
                token: "bbbb2222",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        #expect(store.pubkeyCount == 2)

        // Day 20: pubkeyA refreshes its registration; pubkeyB stays inactive.
        let day20 = baseDate.addingTimeInterval(20 * 24 * 60 * 60)
        clock.value = day20
        store.register(
            pubkeyHex: pubkeyA,
            device: DeviceRegistration(
                token: "aaaa1111",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: day20
            ),
            now: day20
        )

        // Day 29: both are still active.
        let day29 = baseDate.addingTimeInterval(29 * 24 * 60 * 60)
        clock.value = day29
        #expect(store.pubkeyCount == 2)

        // Day 30: pubkeyB hits the 30-day inactivity TTL and is pruned; pubkeyA survives.
        let day30 = baseDate.addingTimeInterval(30 * 24 * 60 * 60)
        clock.value = day30
        let removed = store.pruneExpired(now: day30)
        #expect(removed == 1)
        #expect(store.pubkeyCount == 1)
        #expect(store.devices(forPubkeyHex: pubkeyB, now: day30).isEmpty)
        #expect(store.devices(forPubkeyHex: pubkeyA, now: day30).count == 1)

        // Reloading from disk at Day 50 (30 days after Day 20) prunes pubkeyA as well.
        let day50 = day20.addingTimeInterval(30 * 24 * 60 * 60)
        let reloaded = RegistrationStore(
            persistenceURL: persistURL,
            registrationTTL: RegistrationStore.defaultRegistrationTTL,
            now: { day50 }
        )
        #expect(reloaded.pubkeyCount == 0)
        #expect(reloaded.allRegisteredPubkeys.isEmpty)
    }

    @Test func relayWatcherRefreshesSubscriptionsAfterReadPathPrunesExpiredKey() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedValue(baseDate)
        let store = RegistrationStore(
            registrationTTL: RegistrationStore.defaultRegistrationTTL,
            now: { clock.value }
        )
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        let sentFrames = LockedList<String>()
        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            frameSender: { sentFrames.append($0) }
        )

        let pubkey = String(repeating: "c", count: 64)
        store.register(
            pubkeyHex: pubkey,
            device: DeviceRegistration(
                token: "cccc3333",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        watcher.refreshSubscriptions()
        #expect(sentFrames.snapshot.count == 1)
        #expect(sentFrames.snapshot.last?.contains(pubkey) == true)

        // Advance past 30-day TTL and simulate `/health` reading `pubkeyCount`,
        // which prunes the expired entry BEFORE the periodic sweep runs.
        clock.value = baseDate.addingTimeInterval(31 * 24 * 60 * 60)
        #expect(store.pubkeyCount == 0)

        // Periodic sweep must still detect the drifted subscription set and emit CLOSE.
        watcher.sweepExpiredAndRefreshIfNeeded()
        #expect(sentFrames.snapshot.count == 2)
        #expect(sentFrames.snapshot.last == #"["CLOSE","bitchat-push-1059"]"#)

        // Calling sweep again with no further change must not emit redundant frames.
        watcher.sweepExpiredAndRefreshIfNeeded()
        #expect(sentFrames.snapshot.count == 2)
    }
}

private final class LockedValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { self.storage = initial }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class LockedList<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.withLock { items.append(item) } }
    var snapshot: [T] { lock.withLock { items } }
}
